{ TransportSecurityClientOptions.E2E.Test -- loopback coverage of the
  outbound TLS client options (ADR-0050) on every platform.

  A background thread serves each connection through the package's own
  server accept backend (memory-BIO OpenSSL on Unix-not-Darwin, SChannel on
  Windows, Secure Transport on macOS) over a real loopback socket. The client
  side is the production StartTransportSecurity path and HTTPClient, so each
  case exercises the platform's native client backend end to end. Requiring a
  client certificate uses the test-only server seam, and on macOS reading
  back the trust passes' network-fetch settings uses the test-only client
  seam. The Unix bounded-read test uses the thread's first two socket
  waits to deliver signals through pselect. }

program TransportSecurityClientOptions.E2E.Test;

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads, { must come first so the server TThread has a thread driver }
  {$ENDIF}
  Classes,
  SysUtils,
  {$IFDEF UNIX}
  BaseUnix,
  InitC,
  Sockets,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  WinSock2,
  {$ENDIF}
  Process,
  base64,
  HTTPClient,
  HTTPClient.Connection,
  HTTPClient.Limits,
  TestingPascalLibrary,
  Tests.HTTPMockServer,
  Tests.RetrievalRecorder,
  TransportSecurity;

const
  FIXTURES = 'packages/httpclient/source/fixtures/';
  {$IFDEF DARWIN}
  { Apple's SSL policy rejects the ten-year package leaf, so Darwin serves
    the short-lived native identity issued by the same test PKI. }
  SERVER_PKCS12_PATH =
    'tests/fixtures/registry/localhost-native-identity.p12';
  SERVER_LEAF_PATH =
    'tests/fixtures/registry/localhost-native-leaf-cert.pem';
  {$ELSE}
  SERVER_PKCS12_PATH = FIXTURES + 'localhost-test-identity.p12';
  SERVER_LEAF_PATH = FIXTURES + 'localhost-test-leaf-cert.pem';
  {$ENDIF}
  SELF_SIGNED_PKCS12_PATH = FIXTURES + 'localhost-self-signed-dev.p12';
  { A clientAuth leaf under its own client intermediate and root. The
    bundle carries the intermediate but not the root, and the requiring
    server trusts only the client root, so the intermediate must travel in
    the client's Certificate message. }
  CLIENT_PKCS12_PATH = FIXTURES + 'client-identity.p12';
  CLIENT_ROOT_PATH = FIXTURES + 'client-root-cert.pem';
  { A clientAuth leaf from the server hierarchy, which the requiring server
    does not trust. }
  FOREIGN_CLIENT_PKCS12_PATH =
    FIXTURES + 'localhost-wrong-purpose-identity.p12';
  { A public host LWPT's live-network tests already contact. }
  LIVE_HTTPS_URL = 'https://github.com/';
  TEST_ROOT_PATH = FIXTURES + 'test-root-cert.pem';
  UNRELATED_ROOT_PATH = FIXTURES + 'unrelated-root-cert.pem';
  { A leaf served without its issuer, whose AIA, OCSP, and CRL URLs point at
    never-routed TEST-NET-1 (192.0.2.1): a fetch would block for seconds. }
  UNREACHABLE_AIA_PKCS12_PATH =
    FIXTURES + 'localhost-unreachable-aia-identity.p12';
  { The same shape, but the URLs point at the local retrieval recorder so a
    fetch is observable. trustd on macOS 26.7.2 no longer fetches the
    127.0.0.1:6741 URLs (Tests.RetrievalRecorder), so Darwin uses the leaf
    naming http://localhost/ and the recorder's default-port endpoint. }
  {$IFDEF DARWIN}
  LOOPBACK_AIA_PKCS12_PATH =
    FIXTURES + 'localhost-default-port-aia-identity.p12';
  LOOPBACK_AIA_RECORDER = rreLocalhostDefaultPort;
  {$ELSE}
  LOOPBACK_AIA_PKCS12_PATH = FIXTURES + 'localhost-loopback-aia-identity.p12';
  LOOPBACK_AIA_RECORDER = rreLoopbackPort;
  {$ENDIF}
  { Anchor-only evaluation is offline, so it must finish far inside any
    network retrieval timeout (15 s by default on Windows). }
  OFFLINE_VERIFICATION_BUDGET_MILLISECONDS = 8000;
  PKCS12_PASSPHRASE = 'test-only';
  MISMATCHED_HOST = 'mismatch.invalid';
  CLIENT_REQUEST = 'GET / HTTP/1.1'#13#10'Host: localhost'#13#10 +
    'Connection: close'#13#10#13#10;
  RESPONSE_BODY = 'ok';
  OK_RESPONSE = 'HTTP/1.1 200 OK'#13#10'Content-Length: 2'#13#10 +
    'Connection: close'#13#10#13#10 + RESPONSE_BODY;
  STEP_TIMEOUT_MILLISECONDS = 10000;
  SPLIT_PREFIX_SENT = 1;
  SPLIT_RELEASED = 2;
  OPENING_BUDGET_MS = 1200;
  DELAYED_BYTES = 192 * 1024;
  SERVER_JOIN_MILLISECONDS = 15000;
  RECEIVE_CHUNK_SIZE = 4096;
  FAILED_SERVER_CONSTRUCTION_PROBE = '--failed-server-construction-probe';
  {$IFDEF UNIX}
  RESET_CLIENT_PROBE = '--reset-client-probe';
  {$ENDIF}
  IDENTITY_OPEN_FAILURE_EXIT_CODE = 1;
  FAILED_SERVER_CONSTRUCTION_TIMEOUT_MILLISECONDS = 5000;
  CHILD_CLEANUP_TIMEOUT_MILLISECONDS = 2000;

type
  TLoopbackTiming = (ltNormal, ltSilent, ltSplitReply, ltInterruptedWrite,
    {$IFDEF UNIX}ltResetAfterRequest,{$ENDIF}
    ltBufferedRecords, ltHeldSplit, ltCorruptRecord,
    ltCleanCloseOnly, ltEofWithoutCloseNotify, ltTruncatedHeaderEof,
    ltTruncatedBodyEof, ltTrickleProgress, ltPollBudgetBurst,
    ltTwoAnswers);
  TClientTiming = (ctRequest, ctBounded, ctHandshakeOnly, ctBlocking);

  TServedConnection = record
    HandshakeRecords: TBytes;
    HandshakeSucceeded: Boolean;
    ReplySplitAt: QWord;
    Error: string;
  end;

  { Serves one TLS connection per configured response, in order, through the
    public server API over a nonblocking accepted socket. }
  TLoopbackTLSServer = class(TThread)
  private
    FContext: TTransportSecurityServerContext;
    FListenSocket: TSocket;
    FPort: Word;
    FClientAnchors: TBytes;
    FResponses: array of AnsiString;
    FResults: array of TServedConnection;
    FServed: Integer;
    FStarted: Boolean;
    FJoined: Boolean;
    FTiming: TLoopbackTiming;
    FSplitState: LongInt;
    procedure Flush(const ASocket: TSocket;
      var AConnection: TTransportSecurityConnection);
    function Receive(const ASocket: TSocket;
      var AConnection: TTransportSecurityConnection;
      const AHandshakeIndex: Integer = -1): Boolean;
    procedure ServeOne(const ASocket: TSocket; const AIndex: Integer);
  protected
    procedure Execute; override;
  public
    constructor Create(const APkcs12Path: string;
      const AValidation: TTransportSecurityServerIdentityValidation;
      const AResponses: array of AnsiString;
      const ARequireClientCertificate: Boolean = False;
      const ATiming: TLoopbackTiming = ltNormal);
    destructor Destroy; override;
    procedure Join;
    procedure WaitServed(const ACount: Integer);
    procedure WaitForSplitPrefix;
    procedure ReleaseTail;
    function Outcome(const AIndex: Integer): TServedConnection;
    property Port: Word read FPort;
    property Served: Integer read FServed;
  end;

  TTransportSecurityClientOptionsE2ETests = class(TTestSuite)
  public
    procedure SetupTests; override;
    procedure TestFailedServerConstructionReportsError;
    {$IFDEF UNIX}
    procedure TestClientResetDoesNotSignal;
    {$ENDIF}
    procedure TestSilentHandshake;
    procedure TestBoundedOpeningExchange;
    procedure TestClearedHandshakeDeadline;
    {$IFDEF UNIX}
    procedure TestInterruptedBlockingSession;
    procedure TestInterruptedRequestDeadline;
    procedure TestBoundedReadRetriesSignalsWithinBudget;
    {$ENDIF}
    procedure TestBoundedReadDrainsBufferedPlaintextAndRecords;
    procedure TestBoundedReadPartialTimeoutRetryAndClear;
    procedure TestBoundedReadRaisesOnCorruptCiphertext;
    procedure TestBoundedReadDistinguishesCleanCloseFromTruncatedEof;
    procedure TestBoundedReadBoundsContinuousWireProgressAndRecovers;
    procedure TestBoundedReadBoundsNativeLoopsAndPollBudget;
    procedure TestBoundedReadRejectsInvalidArgumentsAndActiveSessionDeadline;
    procedure TestAnchorsOnlyVerifiesConfiguredCA;
    procedure TestAnchorsOnlyRejectsUnrelatedCA;
    procedure TestAnchorsOnlyNeverFetchesUnreachableURLs;
    procedure TestAnchorPassMakesNoObservableRetrieval;
    procedure TestAnchorPassEvaluatesWithNetworkFetchDisabled;
    procedure TestSystemAndAnchorsVerifiesConfiguredCA;
    procedure TestSystemAndAnchorsRejectsUnrelatedCA;
    procedure TestPeerCertificateIsServerLeaf;
    procedure TestClientIdentitySatisfiesRequiringServer;
    procedure TestRequiringServerRefusesAnonymousClient;
    procedure TestInsecureSkipVerifyAcceptsSelfSignedServer;
    procedure TestSelfSignedServerFailsWithoutInsecureSkipVerify;
    procedure TestInsecureSkipVerifyAcceptsHostMismatch;
    procedure TestHostMismatchFailsVerification;
    procedure TestServerNameAndIPIdentity;
    procedure TestHTTPClientTrustsPrivateCA;
    procedure TestConnectionServesTwoRequests;
    procedure TestHTTPClientClassifiesVerificationFailures;
    procedure TestHTTPClientSameOriginRedirectKeepsOptions;
    procedure TestHTTPClientCrossOriginRedirectDropsOptions;
    procedure TestHTTPClientRejectsInvalidOptionsBeforeConnecting;
    procedure TestRequiringServerRefusesForeignClientIdentity;
    procedure TestHTTPClientRejectsMalformedAnchorBeforeConnecting;
    procedure TestHTTPClientRejectsCorruptIdentityBeforeConnecting;
    procedure TestHTTPClientRejectsWrongPassphraseBeforeConnecting;
    procedure TestLiveTrustModesDifferOnSystemStore;
    procedure TestHTTPClientSameOriginRedirectKeepsInsecureMode;
    procedure TestHTTPClientCrossOriginRedirectDropsInsecureMode;
    procedure TestHTTPClientSameOriginRedirectKeepsClientIdentity;
    procedure TestHTTPClientCrossOriginRedirectDropsClientIdentity;
    procedure TestHTTPClientDowngradeRedirectDropsCredentials;
  end;

{ ── platform sockets ─────────────────────────────────────────────── }

{$IFDEF MSWINDOWS}
const
  INVALID_TEST_SOCKET = TSocket(INVALID_SOCKET);
{$ELSE}
const
  INVALID_TEST_SOCKET = TSocket(-1);
{$ENDIF}

function TestSocketValid(const ASocket: TSocket): Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := ASocket <> TSocket(INVALID_SOCKET);
  {$ELSE}
  Result := ASocket >= 0;
  {$ENDIF}
end;

procedure CloseTestSocket(var ASocket: TSocket);
begin
  if not TestSocketValid(ASocket) then
    Exit;
  {$IFDEF MSWINDOWS}
  WinSock2.closesocket(ASocket);
  {$ELSE}
  CloseSocket(ASocket);
  {$ENDIF}
  ASocket := INVALID_TEST_SOCKET;
end;

procedure SetTestSocketNonblocking(const ASocket: TSocket);
{$IFDEF MSWINDOWS}
var
  Mode: u_long;
begin
  Mode := 1;
  if WinSock2.ioctlsocket(ASocket, LongInt(FIONBIO), Mode) <> 0 then
    raise Exception.Create('ioctlsocket(FIONBIO) failed');
end;
{$ELSE}
var
  Flags: LongInt;
begin
  Flags := FpFcntl(ASocket, F_GETFL, 0);
  if (Flags < 0) or (FpFcntl(ASocket, F_SETFL, Flags or O_NONBLOCK) < 0) then
    raise Exception.Create('fcntl(O_NONBLOCK) failed');
end;
{$ENDIF}

function TestSocketWouldBlock: Boolean;
begin
  {$IFDEF MSWINDOWS}
  Result := WinSock2.WSAGetLastError = WSAEWOULDBLOCK;
  {$ELSE}
  Result := (FpGetErrno = ESysEAGAIN) or (FpGetErrno = ESysEWOULDBLOCK);
  {$ENDIF}
end;

function TestSend(const ASocket: TSocket; const ABuffer: Pointer;
  const ALength: Integer): Integer;
begin
  {$IFDEF MSWINDOWS}
  Result := WinSock2.send(ASocket, ABuffer^, ALength, 0);
  {$ELSE}
  Result := FpSend(ASocket, ABuffer, ALength, 0);
  {$ENDIF}
end;

function TestReceive(const ASocket: TSocket; const ABuffer: Pointer;
  const ALength: Integer): Integer;
begin
  {$IFDEF MSWINDOWS}
  Result := WinSock2.recv(ASocket, ABuffer^, ALength, 0);
  {$ELSE}
  Result := FpRecv(ASocket, ABuffer, ALength, 0);
  {$ENDIF}
end;

function CreateLoopbackListener(out APort: Word): TSocket;
{$IFDEF MSWINDOWS}
var
  Address: TSockAddrIn;
  AddressLength: LongInt;
begin
  Result := WinSock2.socket(AF_INET, SOCK_STREAM, 0);
  if not TestSocketValid(Result) then
    raise Exception.Create('socket() failed');
  try
    FillChar(Address, SizeOf(Address), 0);
    Address.sin_family := AF_INET;
    Address.sin_port := 0;
    Address.sin_addr.S_addr := WinSock2.inet_addr('127.0.0.1');
    if WinSock2.bind(Result, PSockAddr(@Address), SizeOf(Address)) <> 0 then
      raise Exception.Create('bind() failed');
    if WinSock2.listen(Result, 4) <> 0 then
      raise Exception.Create('listen() failed');
    AddressLength := SizeOf(Address);
    if WinSock2.getsockname(Result, PSockAddr(@Address)^, AddressLength) <> 0 then
      raise Exception.Create('getsockname() failed');
    APort := WinSock2.ntohs(Address.sin_port);
  except
    CloseTestSocket(Result);
    raise;
  end;
end;
{$ELSE}
var
  Address: TInetSockAddr;
  AddressLength: TSocklen;
begin
  Result := FpSocket(AF_INET, SOCK_STREAM, 0);
  if not TestSocketValid(Result) then
    raise Exception.Create('socket() failed');
  try
    FillChar(Address, SizeOf(Address), 0);
    Address.sin_family := AF_INET;
    Address.sin_port := 0;
    Address.sin_addr := StrToNetAddr('127.0.0.1');
    if FpBind(Result, @Address, SizeOf(Address)) <> 0 then
      raise Exception.Create('bind() failed');
    if FpListen(Result, 4) <> 0 then
      raise Exception.Create('listen() failed');
    AddressLength := SizeOf(Address);
    if FpGetSockName(Result, @Address, @AddressLength) <> 0 then
      raise Exception.Create('getsockname() failed');
    APort := NToHs(Address.sin_port);
  except
    CloseTestSocket(Result);
    raise;
  end;
end;
{$ENDIF}

{ Waits up to ATimeoutMilliseconds for a pending connection. }
function AcceptWithin(const AListenSocket: TSocket;
  const ATimeoutMilliseconds: Integer): TSocket;
var
  ReadSet: TFDSet;
  Ready: Integer;
  {$IFDEF MSWINDOWS}
  Timeout: TTimeVal;
  {$ENDIF}
begin
  Result := INVALID_TEST_SOCKET;
  {$IFDEF MSWINDOWS}
  FillChar(ReadSet, SizeOf(ReadSet), 0);
  ReadSet.fd_count := 1;
  ReadSet.fd_array[0] := AListenSocket;
  Timeout.tv_sec := ATimeoutMilliseconds div 1000;
  Timeout.tv_usec := (ATimeoutMilliseconds mod 1000) * 1000;
  Ready := WinSock2.select(0, @ReadSet, nil, nil, @Timeout);
  if Ready > 0 then
    Result := WinSock2.accept(AListenSocket, nil, nil);
  {$ELSE}
  FpFD_ZERO(ReadSet);
  FpFD_SET(AListenSocket, ReadSet);
  Ready := FpSelect(AListenSocket + 1, @ReadSet, nil, nil,
    ATimeoutMilliseconds);
  if Ready > 0 then
    Result := FpAccept(AListenSocket, nil, nil);
  {$ENDIF}
end;

{$IFDEF UNIX}
{ The timed cases signal the client thread while it connects. An interrupted
  connect continues in the kernel, so wait for its result: 0 when connected. }
function InterruptedConnectError(const ASocket: TSocket): Integer;
var
  Entry: TPollFD;
  Deadline: QWord;
  Ready: Integer;
  ResultLength: TSockLen;
begin
  Deadline := GetTickCount64 + STEP_TIMEOUT_MILLISECONDS;
  repeat
    if GetTickCount64 >= Deadline then Exit(ESysETIMEDOUT);
    Entry.fd := ASocket;
    Entry.events := POLLOUT;
    Entry.revents := 0;
    Ready := FpPoll(@Entry, 1, 50);
    if (Ready < 0) and (fpgeterrno <> ESysEINTR) then Exit(fpgeterrno);
  until Ready > 0;
  ResultLength := SizeOf(Result);
  if FpGetSockOpt(ASocket, SOL_SOCKET, SO_ERROR, @Result, @ResultLength) <> 0 then
    Result := SocketError;
end;
{$ENDIF}

function ConnectLoopback(const APort: Word): TSocket;
{$IFDEF MSWINDOWS}
var
  Address: TSockAddrIn;
begin
  Result := WinSock2.socket(AF_INET, SOCK_STREAM, 0);
  if not TestSocketValid(Result) then
    raise Exception.Create('client socket() failed');
  FillChar(Address, SizeOf(Address), 0);
  Address.sin_family := AF_INET;
  Address.sin_port := WinSock2.htons(APort);
  Address.sin_addr.S_addr := WinSock2.inet_addr('127.0.0.1');
  if WinSock2.connect(Result, PSockAddr(@Address), SizeOf(Address)) <> 0 then
  begin
    CloseTestSocket(Result);
    raise Exception.Create('client connect() failed');
  end;
end;
{$ELSE}
var
  Address: TInetSockAddr;
  ConnectError: Integer;
begin
  Result := FpSocket(AF_INET, SOCK_STREAM, 0);
  if not TestSocketValid(Result) then
    raise Exception.Create('client socket() failed');
  FillChar(Address, SizeOf(Address), 0);
  Address.sin_family := AF_INET;
  Address.sin_port := HToNs(APort);
  Address.sin_addr := StrToNetAddr('127.0.0.1');
  ConnectError := 0;
  if FpConnect(Result, @Address, SizeOf(Address)) <> 0 then
    ConnectError := SocketError;
  if ConnectError = ESysEINTR then
    ConnectError := InterruptedConnectError(Result);
  if ConnectError <> 0 then
  begin
    CloseTestSocket(Result);
    raise Exception.CreateFmt('client connect() failed: error %d',
      [ConnectError]);
  end;
end;
{$ENDIF}

{ ── fixtures ─────────────────────────────────────────────────────── }

function LoadFileBytes(const APath: string): TBytes;
var
  Stream: TFileStream;
begin
  Result := nil;
  Stream := TFileStream.Create(APath, fmOpenRead or fmShareDenyWrite);
  try
    SetLength(Result, Stream.Size);
    if Length(Result) > 0 then
      Stream.ReadBuffer(Result[0], Length(Result));
  finally
    Stream.Free;
  end;
end;

{ DER bytes of the first CERTIFICATE block in a PEM file. }
function LoadCertificateDER(const APath: string): TBytes;
const
  PEM_BEGIN = '-----BEGIN CERTIFICATE-----';
  PEM_END = '-----END CERTIFICATE-----';
var
  BodyStart, BodyEnd: Integer;
  Decoded: AnsiString;
  Text: AnsiString;
  Raw: TBytes;
begin
  Result := nil;
  Raw := LoadFileBytes(APath);
  SetString(Text, PAnsiChar(@Raw[0]), Length(Raw));
  BodyStart := Pos(PEM_BEGIN, Text);
  BodyEnd := Pos(PEM_END, Text);
  if (BodyStart = 0) or (BodyEnd <= BodyStart) then
    raise Exception.CreateFmt('%s holds no PEM certificate', [APath]);
  Inc(BodyStart, Length(PEM_BEGIN));
  Decoded := DecodeStringBase64(StringReplace(StringReplace(
    Copy(Text, BodyStart, BodyEnd - BodyStart), #13, '', [rfReplaceAll]),
    #10, '', [rfReplaceAll]));
  SetLength(Result, Length(Decoded));
  if Length(Decoded) > 0 then
    Move(Decoded[1], Result[0], Length(Decoded));
end;

function SameBytes(const A, B: TBytes): Boolean;
begin
  Result := (Length(A) = Length(B)) and
    ((Length(A) = 0) or (CompareByte(A[0], B[0], Length(A)) = 0));
end;

function AnchorsOnly(const APath: string): TTransportSecurityClientOptions;
begin
  Result := DefaultTransportSecurityClientOptions;
  Result.TrustAnchors := LoadFileBytes(APath);
  Result.TrustMode := tstmAnchorsOnly;
end;

function SystemAndAnchors(const APath: string): TTransportSecurityClientOptions;
begin
  Result := DefaultTransportSecurityClientOptions;
  Result.TrustAnchors := LoadFileBytes(APath);
  Result.TrustMode := tstmSystemAndAnchors;
end;

function InsecureOptions: TTransportSecurityClientOptions;
begin
  Result := DefaultTransportSecurityClientOptions;
  Result.InsecureSkipVerify := True;
end;

function ClientIdentityOptions: TTransportSecurityClientOptions;
begin
  Result := AnchorsOnly(TEST_ROOT_PATH);
  Result.ClientPkcs12 := LoadFileBytes(CLIENT_PKCS12_PATH);
  Result.ClientPkcs12Passphrase := PKCS12_PASSPHRASE;
end;

function RedirectResponse(const ALocation: string): AnsiString;
begin
  Result := AnsiString('HTTP/1.1 302 Found'#13#10'Location: ' + ALocation +
    #13#10'Content-Length: 0'#13#10'Connection: close'#13#10#13#10);
end;

{ ── loopback server ──────────────────────────────────────────────── }

constructor TLoopbackTLSServer.Create(const APkcs12Path: string;
  const AValidation: TTransportSecurityServerIdentityValidation;
  const AResponses: array of AnsiString;
  const ARequireClientCertificate: Boolean; const ATiming: TLoopbackTiming);
var
  I: Integer;
begin
  FListenSocket := INVALID_TEST_SOCKET;
  inherited Create(True);
  FreeOnTerminate := False;
  FTiming := ATiming;
  FClientAnchors := nil;
  if ARequireClientCertificate then
    FClientAnchors := LoadFileBytes(CLIENT_ROOT_PATH);
  SetLength(FResponses, Length(AResponses));
  for I := 0 to High(AResponses) do
    FResponses[I] := AResponses[I];
  SetLength(FResults, Length(AResponses));
  FContext := TTransportSecurityServerContext.Create(
    LoadFileBytes(APkcs12Path), PKCS12_PASSPHRASE, AValidation);
  FListenSocket := CreateLoopbackListener(FPort);
  Start;
  FStarted := True;
end;

destructor TLoopbackTLSServer.Destroy;
begin
  { TThread.Destroy handles a worker still suspended at construction. }
  if FStarted then
  begin
    Terminate;
    if not FJoined then WaitFor;
  end;
  CloseTestSocket(FListenSocket);
  CloseTransportSecurityServerContext(FContext);
  inherited Destroy;
end;

procedure TLoopbackTLSServer.Join;
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  while not Finished do
  begin
    if GetTickCount64 - StartedAt > SERVER_JOIN_MILLISECONDS then
    begin
      Terminate;
      raise Exception.Create('loopback TLS server did not finish');
    end;
    Sleep(1);
  end;
  { A thread can be joined only once. }
  if not FJoined then WaitFor;
  FJoined := True;
end;

procedure TLoopbackTLSServer.WaitServed(const ACount: Integer);
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  while (FServed < ACount) and not Finished and
        (GetTickCount64 - StartedAt <= SERVER_JOIN_MILLISECONDS) do
    Sleep(1);
end;

procedure TLoopbackTLSServer.WaitForSplitPrefix;
var
  Started: QWord;
begin
  Started := GetTickCount64;
  while InterlockedCompareExchange(FSplitState, 0, 0) <> SPLIT_PREFIX_SENT do
  begin
    if Finished or (GetTickCount64 - Started >= STEP_TIMEOUT_MILLISECONDS) then
      raise Exception.Create('server did not send the split record prefix');
    Sleep(1);
  end;
end;

procedure TLoopbackTLSServer.ReleaseTail;
begin
  InterlockedExchange(FSplitState, SPLIT_RELEASED);
end;

function TLoopbackTLSServer.Outcome(const AIndex: Integer): TServedConnection;
begin
  Result := FResults[AIndex];
end;

procedure TLoopbackTLSServer.Flush(const ASocket: TSocket;
  var AConnection: TTransportSecurityConnection);
var
  Buffer: Pointer;
  Pending: Integer;
  Sent: Integer;
begin
  Pending := TransportSecurityGetCiphertext(AConnection, Buffer);
  if Pending <= 0 then
    Exit;
  Sent := TestSend(ASocket, Buffer, Pending);
  if Sent > 0 then
    TransportSecurityConsumeCiphertext(AConnection, Sent)
  else if (Sent < 0) and not TestSocketWouldBlock then
    raise Exception.Create('server send() failed');
end;

function TLoopbackTLSServer.Receive(const ASocket: TSocket;
  var AConnection: TTransportSecurityConnection;
  const AHandshakeIndex: Integer): Boolean;
var
  Offset: Integer;
  Buffer: array[0..RECEIVE_CHUNK_SIZE - 1] of Byte;
  Flow: TTransportSecurityInputFlow;
  Received: Integer;
  Wanted: Integer;
begin
  Result := True;
  Flow := TransportSecurityServerInputFlow(AConnection);
  Wanted := Flow.HighWatermark - Flow.BufferedBytes;
  if Wanted > Length(Buffer) then
    Wanted := Length(Buffer);
  if Flow.Backpressured or (Wanted <= 0) then
    Exit;
  Received := TestReceive(ASocket, @Buffer[0], Wanted);
  if Received > 0 then
  begin
    if AHandshakeIndex >= 0 then
    begin
      Offset := Length(FResults[AHandshakeIndex].HandshakeRecords);
      if Offset + Received <= 65536 then
      begin
        SetLength(FResults[AHandshakeIndex].HandshakeRecords, Offset + Received);
        Move(Buffer[0], FResults[AHandshakeIndex].HandshakeRecords[Offset], Received);
      end;
    end;
    if TransportSecurityFeedCiphertext(AConnection, @Buffer[0], Received) <>
       Received then
      raise Exception.Create('server ciphertext feed was partial');
  end
  else if Received = 0 then
    Result := False
  else if not TestSocketWouldBlock then
    raise Exception.Create('server recv() failed');
end;

procedure TLoopbackTLSServer.ServeOne(const ASocket: TSocket;
  const AIndex: Integer);
var
  Buffer: array[0..1023] of Byte;
  Burst: AnsiString;
  Ciphertext: Pointer;
  Chunk: AnsiString;
  Connection: TTransportSecurityConnection;
  Deadline: QWord;
  Pending, SentCount, SentOffset: Integer;
  AnswersLeft: Integer;
  {$IFDEF UNIX}
  Linger: record
    Enabled, Seconds: cint;
  end;
  {$ENDIF}
  ReadResult: TTransportSecurityIOResult;
  Request: AnsiString;
  State: TTransportSecurityState;
  WriteResult: TTransportSecurityIOResult;
begin
  FillChar(Connection, SizeOf(Connection), 0);
  Deadline := GetTickCount64 + STEP_TIMEOUT_MILLISECONDS;
  if FTiming = ltSilent then
  begin
    { Bound the negative case even if the client never times out. }
    while not Terminated and (GetTickCount64 < Deadline) do
      Sleep(5);
    Exit;
  end;
  if FTiming in [ltSplitReply, ltInterruptedWrite] then
    Sleep(100);
  BeginTransportSecurityServer(Connection, FContext);
  try
    if Length(FClientAnchors) > 0 then
      TransportSecurityTestRequireClientCertificate(Connection,
        FClientAnchors);
    repeat
      if Terminated or (GetTickCount64 > Deadline) then
        raise Exception.Create('server handshake timed out');
      if TransportSecurityPendingCiphertext(Connection) > 0 then
        Flush(ASocket, Connection)
      else
      begin
        State := TransportSecurityServerHandshake(Connection);
        case State of
          tssDone:
            if TransportSecurityPendingCiphertext(Connection) = 0 then
              Break;
          tssWantRead:
            if not Receive(ASocket, Connection, AIndex) then
              raise Exception.Create('client closed during the handshake');
          tssWantWrite:
            Flush(ASocket, Connection);
        else
          raise Exception.Create('server handshake failed: ' +
            TransportSecurityServerFailureReason);
        end;
      end;
      Sleep(1);
    until False;
    FResults[AIndex].HandshakeSucceeded := True;

    if FTiming in [ltBufferedRecords, ltHeldSplit,
       ltCorruptRecord, ltCleanCloseOnly, ltEofWithoutCloseNotify,
       ltTruncatedHeaderEof, ltTruncatedBodyEof, ltTrickleProgress,
       ltPollBudgetBurst] then
    begin
      Request := '';
      repeat
        if Terminated or (GetTickCount64 > Deadline) then
          raise Exception.Create('server bounded-read trigger timed out');
        if TransportSecurityPendingCiphertext(Connection) > 0 then
          Flush(ASocket, Connection)
        else
        begin
          ReadResult := TransportSecurityServerRead(Connection, Buffer,
            Length(Buffer));
          if ReadResult.BytesProcessed > 0 then
          begin
            SetString(Chunk, PAnsiChar(@Buffer[0]), ReadResult.BytesProcessed);
            Request := Request + Chunk;
            if Pos('GO', Request) > 0 then
              Break;
          end;
          case ReadResult.State of
            tssDone:
              ;
            tssWantRead:
              if not Receive(ASocket, Connection) then
                Exit;
            tssWantWrite:
              Flush(ASocket, Connection);
          else
            raise Exception.Create('server trigger read failed');
          end;
        end;
        Sleep(1);
      until False;

      if FTiming = ltCleanCloseOnly then
      begin
        if CloseTransportSecurityServerGracefully(Connection) <> tssError then
          while TransportSecurityPendingCiphertext(Connection) > 0 do
          begin
            Flush(ASocket, Connection);
            Sleep(1);
          end;
        Exit;
      end;

      if FTiming = ltEofWithoutCloseNotify then
        Exit;

      if FTiming in [ltTruncatedHeaderEof, ltTruncatedBodyEof] then
      begin
        Chunk := AnsiString(StringOfChar('T', 64));
        WriteResult := TransportSecurityServerWrite(Connection, @Chunk[1],
          Length(Chunk));
        if WriteResult.BytesProcessed <> Length(Chunk) then
          raise Exception.Create('server truncated payload write was short');
        Pending := TransportSecurityGetCiphertext(Connection, Ciphertext);
        if FTiming = ltTruncatedHeaderEof then
          SentCount := 3
        else
          SentCount := 10;
        if (Pending <= SentCount) or
           (TestSend(ASocket, Ciphertext, SentCount) <> SentCount) then
          raise Exception.Create('could not send truncated TLS record prefix');
        TransportSecurityConsumeCiphertext(Connection, SentCount);
        Exit;
      end;

      if FTiming = ltPollBudgetBurst then
      begin
        Burst := '';
        {$IFNDEF DARWIN}
        { Emit 24 non-application / zero-plaintext TLS records ahead of a
          real payload in one TCP burst so a 0 ms poll exhausts its 16-record
          poll budget without hitting EAGAIN, then a follow-up read recovers
          the payload cleanly. }
        for SentCount := 1 to 24 do
        begin
          TransportSecurityTestQueueServerNonApplicationRecord(Connection);
          while TransportSecurityPendingCiphertext(Connection) > 0 do
          begin
            Pending := TransportSecurityGetCiphertext(Connection, Ciphertext);
            SetString(Chunk, PAnsiChar(Ciphertext), Pending);
            Burst := Burst + Chunk;
            TransportSecurityConsumeCiphertext(Connection, Pending);
          end;
        end;
        Chunk := 'AFTER-POLL-BUDGET-RECOVERY';
        {$ELSE}
        { Send one 128-byte encrypted record in one burst; the Darwin client
          clamps SocketReceive to 1 byte so a 0 ms poll hits the 64-read
          socket budget without EAGAIN, then recovers the full record. }
        Chunk := AnsiString(StringOfChar('P', 128));
        {$ENDIF}
        WriteResult := TransportSecurityServerWrite(Connection, @Chunk[1],
          Length(Chunk));
        if WriteResult.BytesProcessed <> Length(Chunk) then
          raise Exception.Create('server poll-budget payload write was short');
        while TransportSecurityPendingCiphertext(Connection) > 0 do
        begin
          Pending := TransportSecurityGetCiphertext(Connection, Ciphertext);
          SetString(Chunk, PAnsiChar(Ciphertext), Pending);
          Burst := Burst + Chunk;
          TransportSecurityConsumeCiphertext(Connection, Pending);
        end;
        SentOffset := 1;
        while SentOffset <= Length(Burst) do
        begin
          if Terminated or (GetTickCount64 > Deadline) then
            raise Exception.Create('server poll-budget burst timed out');
          SentCount := TestSend(ASocket, @Burst[SentOffset],
            Length(Burst) - SentOffset + 1);
          if SentCount > 0 then
            Inc(SentOffset, SentCount)
          else if (SentCount < 0) and not TestSocketWouldBlock then
            raise Exception.Create('server poll-budget send() failed')
          else
            Sleep(1);
        end;
        if CloseTransportSecurityServerGracefully(Connection) <> tssError then
          while TransportSecurityPendingCiphertext(Connection) > 0 do
          begin
            Flush(ASocket, Connection);
            Sleep(1);
          end;
        Exit;
      end;

      if FTiming = ltTrickleProgress then
      begin
        { Keep the client socket continuously making partial-record progress
          past a 180 ms client read deadline for a fixed wall-clock window
          (450 ms, independent of per-Sleep timer coalescing on loaded VMs),
          then send the remainder so the client recovers the full record. }
        Chunk := AnsiString('TRICKLED-PAYLOAD-COMPLETE-' +
          StringOfChar('X', 64));
        WriteResult := TransportSecurityServerWrite(Connection, @Chunk[1],
          Length(Chunk));
        if WriteResult.BytesProcessed <> Length(Chunk) then
          raise Exception.Create('server trickled payload write was short');
        Burst := '';
        while TransportSecurityPendingCiphertext(Connection) > 0 do
        begin
          Pending := TransportSecurityGetCiphertext(Connection, Ciphertext);
          SetString(Chunk, PAnsiChar(Ciphertext), Pending);
          Burst := Burst + Chunk;
          TransportSecurityConsumeCiphertext(Connection, Pending);
        end;
        SentOffset := 1;
        Deadline := GetTickCount64 + 450;
        while (GetTickCount64 < Deadline) and (SentOffset < Length(Burst)) do
        begin
          if Terminated then
            Exit;
          SentCount := TestSend(ASocket, @Burst[SentOffset], 1);
          if SentCount = 1 then
          begin
            Inc(SentOffset);
            Sleep(15);
          end
          else if (SentCount < 0) and not TestSocketWouldBlock then
            raise Exception.Create('server trickle send() failed')
          else
            Sleep(1);
        end;
        Deadline := GetTickCount64 + STEP_TIMEOUT_MILLISECONDS;
        while SentOffset <= Length(Burst) do
        begin
          if Terminated or (GetTickCount64 > Deadline) then
            raise Exception.Create('server trickle tail timed out');
          SentCount := TestSend(ASocket, @Burst[SentOffset],
            Length(Burst) - SentOffset + 1);
          if SentCount > 0 then
            Inc(SentOffset, SentCount)
          else if (SentCount < 0) and not TestSocketWouldBlock then
            raise Exception.Create('server trickle tail send() failed')
          else
            Sleep(1);
        end;
        if CloseTransportSecurityServerGracefully(Connection) <> tssError then
          while TransportSecurityPendingCiphertext(Connection) > 0 do
          begin
            Flush(ASocket, Connection);
            Sleep(1);
          end;
        Exit;
      end;

      if FTiming = ltCorruptRecord then
      begin
        { Malformed TLS application-data record (21 bytes) sent directly on the
          wire so every client backend fails decryption. }
        Chunk := #$17#$03#$03#$00#$10'corrupt-tls-data';
        if TestSend(ASocket, @Chunk[1], Length(Chunk)) <> Length(Chunk) then
          raise Exception.Create('could not send corrupt TLS record');
        Sleep(200);
        Exit;
      end;

      if FTiming = ltBufferedRecords then
      begin
        { Encrypt two separate TLS records into one local ciphertext burst
          (draining server ciphertext between writes per the server contract)
          and send them together so both arrive in one TCP burst and stay
          buffered inside the client TLS layer (including SChannel
          EncryptedInput). }
        Burst := '';
        Chunk := AnsiString(StringOfChar('A', 2000));
        WriteResult := TransportSecurityServerWrite(Connection, @Chunk[1],
          Length(Chunk));
        if WriteResult.BytesProcessed <> Length(Chunk) then
          raise Exception.Create('server write 1 was short');
        while TransportSecurityPendingCiphertext(Connection) > 0 do
        begin
          Pending := TransportSecurityGetCiphertext(Connection, Ciphertext);
          SetString(Chunk, PAnsiChar(Ciphertext), Pending);
          Burst := Burst + Chunk;
          TransportSecurityConsumeCiphertext(Connection, Pending);
        end;
        Chunk := 'SECOND-RECORD';
        WriteResult := TransportSecurityServerWrite(Connection, @Chunk[1],
          Length(Chunk));
        if WriteResult.BytesProcessed <> Length(Chunk) then
          raise Exception.Create('server write 2 was short');
        while TransportSecurityPendingCiphertext(Connection) > 0 do
        begin
          Pending := TransportSecurityGetCiphertext(Connection, Ciphertext);
          SetString(Chunk, PAnsiChar(Ciphertext), Pending);
          Burst := Burst + Chunk;
          TransportSecurityConsumeCiphertext(Connection, Pending);
        end;
        SentOffset := 1;
        while SentOffset <= Length(Burst) do
        begin
          if Terminated or (GetTickCount64 > Deadline) then
            raise Exception.Create('server buffered burst timed out');
          SentCount := TestSend(ASocket, @Burst[SentOffset],
            Length(Burst) - SentOffset + 1);
          if SentCount > 0 then
            Inc(SentOffset, SentCount)
          else if (SentCount < 0) and not TestSocketWouldBlock then
            raise Exception.Create('server burst send() failed')
          else
            Sleep(1);
        end;
        Request := '';
        repeat
          if Terminated or (GetTickCount64 > Deadline) then
            raise Exception.Create('server wait for DONE timed out');
          ReadResult := TransportSecurityServerRead(Connection, Buffer,
            Length(Buffer));
          if ReadResult.BytesProcessed > 0 then
          begin
            SetString(Chunk, PAnsiChar(@Buffer[0]), ReadResult.BytesProcessed);
            Request := Request + Chunk;
            if Pos('DONE', Request) > 0 then
              Break;
          end;
          if ReadResult.State = tssWantRead then
          begin
            if not Receive(ASocket, Connection) then
              Exit;
          end
          else if ReadResult.State = tssWantWrite then
            Flush(ASocket, Connection)
          else if ReadResult.State <> tssDone then
            raise Exception.Create('server DONE read failed');
          Sleep(1);
        until False;
        Chunk := 'TAIL';
        WriteResult := TransportSecurityServerWrite(Connection, @Chunk[1],
          Length(Chunk));
        if WriteResult.BytesProcessed <> Length(Chunk) then
          raise Exception.Create('server TAIL write was short');
        while TransportSecurityPendingCiphertext(Connection) > 0 do
        begin
          Flush(ASocket, Connection);
          Sleep(1);
        end;
        if CloseTransportSecurityServerGracefully(Connection) <> tssError then
          while TransportSecurityPendingCiphertext(Connection) > 0 do
          begin
            Flush(ASocket, Connection);
            Sleep(1);
          end;
        Exit;
      end;

      { Keep the two-byte prefix incomplete until the client has checked
        all of its timeouts, even when its thread starts late. }
      Chunk := 'RECOVERED-AFTER-SPLIT';
      WriteResult := TransportSecurityServerWrite(Connection, @Chunk[1],
        Length(Chunk));
      if WriteResult.BytesProcessed <> Length(Chunk) then
        raise Exception.Create('server split payload write was short');
      if (TransportSecurityGetCiphertext(Connection, Ciphertext) < 3) or
         (TestSend(ASocket, Ciphertext, 2) <> 2) then
        raise Exception.Create('could not send partial TLS record prefix');
      TransportSecurityConsumeCiphertext(Connection, 2);
      Deadline := GetTickCount64 + STEP_TIMEOUT_MILLISECONDS;
      InterlockedExchange(FSplitState, SPLIT_PREFIX_SENT);
      while InterlockedCompareExchange(FSplitState, 0, 0) <> SPLIT_RELEASED do
      begin
        if Terminated or (GetTickCount64 > Deadline) then
          raise Exception.Create('client did not release the split record');
        Sleep(1);
      end;
      while TransportSecurityPendingCiphertext(Connection) > 0 do
      begin
        if Terminated or (GetTickCount64 > Deadline) then
          raise Exception.Create('server split record tail timed out');
        Flush(ASocket, Connection);
        Sleep(1);
      end;
      Request := '';
      repeat
        if Terminated or (GetTickCount64 > Deadline) then
          raise Exception.Create('server wait for CLIENT-ACK timed out');
        ReadResult := TransportSecurityServerRead(Connection, Buffer,
          Length(Buffer));
        if ReadResult.BytesProcessed > 0 then
        begin
          SetString(Chunk, PAnsiChar(@Buffer[0]), ReadResult.BytesProcessed);
          Request := Request + Chunk;
          if Pos('CLIENT-ACK', Request) > 0 then
            Break;
        end;
        if ReadResult.State = tssWantRead then
        begin
          if not Receive(ASocket, Connection) then
            Exit;
        end
        else if ReadResult.State = tssWantWrite then
          Flush(ASocket, Connection)
        else if ReadResult.State = tssPeerClosed then
          Exit
        else if ReadResult.State <> tssDone then
          raise Exception.Create('server CLIENT-ACK read failed');
        Sleep(1);
      until False;
      Chunk := 'FINAL-OK';
      WriteResult := TransportSecurityServerWrite(Connection, @Chunk[1],
        Length(Chunk));
      if WriteResult.BytesProcessed <> Length(Chunk) then
        raise Exception.Create('server FINAL-OK write was short');
      while TransportSecurityPendingCiphertext(Connection) > 0 do
      begin
        Flush(ASocket, Connection);
        Sleep(1);
      end;
      if CloseTransportSecurityServerGracefully(Connection) <> tssError then
        while TransportSecurityPendingCiphertext(Connection) > 0 do
        begin
          Flush(ASocket, Connection);
          Sleep(1);
        end;
      Exit;
    end;

    if FTiming = ltInterruptedWrite then
      Sleep(150);
    AnswersLeft := 1;
    if FTiming = ltTwoAnswers then
      AnswersLeft := 2;
    repeat
      Request := '';
      repeat
        if Terminated or (GetTickCount64 > Deadline) then
          raise Exception.Create('server read timed out');
        if TransportSecurityPendingCiphertext(Connection) > 0 then
          Flush(ASocket, Connection)
        else
        begin
          ReadResult := TransportSecurityServerRead(Connection, Buffer,
            Length(Buffer));
          if ReadResult.BytesProcessed > 0 then
          begin
            SetString(Chunk, PAnsiChar(@Buffer[0]), ReadResult.BytesProcessed);
            Request := Request + Chunk;
            if Pos(#13#10#13#10, Request) > 0 then
              Break;
          end;
          case ReadResult.State of
            tssDone:
              ;
            tssWantRead:
              if not Receive(ASocket, Connection) then
                raise Exception.Create('client closed before its request');
            tssWantWrite:
              Flush(ASocket, Connection);
          else
            raise Exception.Create('server read failed');
          end;
        end;
        Sleep(1);
      until False;

      {$IFDEF UNIX}
      if FTiming = ltResetAfterRequest then
      begin
        Linger.Enabled := 1;
        Linger.Seconds := 0;
        if fpSetSockOpt(ASocket, SOL_SOCKET, SO_LINGER, @Linger, SizeOf(Linger)) <> 0 then
          raise Exception.Create('could not configure the loopback reset');
        Exit;
      end;
      {$ENDIF}
      if (FTiming = ltInterruptedWrite) and
         (Request <> StringOfChar('x', DELAYED_BYTES) + CLIENT_REQUEST) then
        raise Exception.Create('request changed during interrupted writes');
      WriteResult := TransportSecurityServerWrite(Connection,
        @FResponses[AIndex][1], Length(FResponses[AIndex]));
      if WriteResult.BytesProcessed <> Length(FResponses[AIndex]) then
        raise Exception.Create('server write did not take the response');
      if FTiming in [ltSplitReply, ltInterruptedWrite] then
      begin
        { A readable socket does not guarantee a complete TLS record. }
        if (TransportSecurityGetCiphertext(Connection, Ciphertext) < 3) or
           (TestSend(ASocket, Ciphertext, 2) <> 2) then
          raise Exception.Create('could not split the response record');
        TransportSecurityConsumeCiphertext(Connection, 2);
        FResults[AIndex].ReplySplitAt := GetTickCount64;
        Sleep(OPENING_BUDGET_MS + 100);
      end;
      while TransportSecurityPendingCiphertext(Connection) > 0 do
      begin
        if Terminated or (GetTickCount64 > Deadline) then
          raise Exception.Create('server write timed out');
        Flush(ASocket, Connection);
        Sleep(1);
      end;
      Dec(AnswersLeft);
    until AnswersLeft = 0;
    { Best-effort close_notify: the client may already have closed. }
    try
      if CloseTransportSecurityServerGracefully(Connection) <> tssError then
        Flush(ASocket, Connection);
    except
      on Exception do
        ;
    end;
  finally
    AbortTransportSecurityServer(Connection);
  end;
end;

procedure TLoopbackTLSServer.Execute;
var
  Accepted: TSocket;
  I: Integer;
begin
  for I := 0 to High(FResponses) do
  begin
    Accepted := INVALID_TEST_SOCKET;
    while not Terminated and not TestSocketValid(Accepted) do
      Accepted := AcceptWithin(FListenSocket, 50);
    if Terminated then
    begin
      CloseTestSocket(Accepted);
      Exit;
    end;
    try
      try
        SetTestSocketNonblocking(Accepted);
        ServeOne(Accepted, I);
      except
        on E: Exception do
          FResults[I].Error := E.Message;
      end;
    finally
      CloseTestSocket(Accepted);
      InterlockedIncrement(FServed);
    end;
  end;
end;

{ ── client helpers ───────────────────────────────────────────────── }

{ One request over the production client: returns the response text and the
  peer certificate observed right after the handshake. Raises whatever
  StartTransportSecurity or the transport raises. }
function ClientExchange(const APort: Word; const AHost: string;
  const AOptions: TTransportSecurityClientOptions;
  out APeerCertificate: TBytes;
  const ATiming: TClientTiming = ctRequest; const ASlow: Boolean = False): AnsiString;
var
  Buffer: array[0..1023] of Byte;
  Chunk: AnsiString;
  Connection: TTransportSecurityConnection;
  Offset: Integer;
  ReadCount: Integer;
  Request: AnsiString;
  Socket: TSocket;
  Written: Integer;
  {$IFDEF UNIX}
  SmallBuffer: LongInt;
  {$ENDIF}
begin
  Result := '';
  APeerCertificate := nil;
  FillChar(Connection, SizeOf(Connection), 0);
  Socket := ConnectLoopback(APort);
  try
    {$IFDEF UNIX}
    if ASlow then
    begin
      SmallBuffer := 4096;
      if fpSetSockOpt(Socket, SOL_SOCKET, SO_SNDBUF, @SmallBuffer,
          SizeOf(SmallBuffer)) <> 0 then
        raise Exception.Create('could not size the client send buffer');
    end;
    {$ENDIF}
    case ATiming of
      ctRequest:
        begin
          SetTestSocketNonblocking(Socket);
          StartTransportSecurity(Connection, Socket, AHost, AOptions,
            GetTickCount64 + STEP_TIMEOUT_MILLISECONDS, STEP_TIMEOUT_MILLISECONDS);
        end;
      ctBlocking:
        StartTransportSecurity(Connection, Socket, AHost, AOptions);
      ctBounded, ctHandshakeOnly:
        StartBoundedTransportSecurity(Connection, Socket, AHost, AOptions,
          OPENING_BUDGET_MS);
    end;
    try
      if ATiming = ctHandshakeOnly then
        TransportSecurityClearDeadline(Connection);
      APeerCertificate := TransportSecurityPeerCertificate(Connection);
      Request := CLIENT_REQUEST;
      if ASlow then
        Request := StringOfChar('x', DELAYED_BYTES) + Request;
      Offset := 0;
      while Offset < Length(Request) do
      begin
        Written := TransportSecurityWrite(Connection, @Request[Offset + 1],
          Length(Request) - Offset);
        if Written <= 0 then
          raise ETransportSecurityError.Create('client write failed');
        Inc(Offset, Written);
      end;
      repeat
        ReadCount := TransportSecurityRead(Connection, Buffer,
          Length(Buffer));
        if ReadCount > 0 then
        begin
          SetString(Chunk, PAnsiChar(@Buffer[0]), ReadCount);
          Result := Result + Chunk;
        end;
      until (ReadCount <= 0) or (Length(Result) >= Length(OK_RESPONSE));
    finally
      CloseTransportSecurity(Connection);
    end;
  finally
    try
      {$IFDEF UNIX}
      { Includes a failed start, for which there was no session to close. }
      if (ATiming in [ctHandshakeOnly, ctBounded]) and
         ((fpFcntl(Socket, F_GETFL, 0) and O_NONBLOCK) <> 0) then
        raise Exception.Create('client socket still nonblocking after close');
      {$ENDIF}
    finally
      CloseTestSocket(Socket);
    end;
  end;
end;

{ Runs one exchange against a fresh single-connection server and returns
  the client's error message ('' on success) plus the server's record. }
function RunExchange(const APkcs12Path: string;
  const AValidation: TTransportSecurityServerIdentityValidation;
  const AHost: string; const AOptions: TTransportSecurityClientOptions;
  const ARequireClientCertificate: Boolean; out AResponse: AnsiString;
  out APeerCertificate: TBytes; out AServed: TServedConnection): string;
var
  Server: TLoopbackTLSServer;
begin
  Result := '';
  AResponse := '';
  APeerCertificate := nil;
  Server := TLoopbackTLSServer.Create(APkcs12Path, AValidation, [OK_RESPONSE],
    ARequireClientCertificate);
  try
    try
      AResponse := ClientExchange(Server.Port, AHost, AOptions,
        APeerCertificate);
    except
      on E: Exception do
        Result := E.Message;
    end;
    Server.Join;
    AServed := Server.Outcome(0);
  finally
    Server.Free;
  end;
end;

function Contains(const AText, AFragment: string): Boolean;
begin
  Result := Pos(LowerCase(AFragment), LowerCase(AText)) > 0;
end;

{ What a step of the retrieval case observed, for its failure message: the
  client's error, how long the exchange took, and every request the
  recorder had seen by then. }
function DescribeRetrievalStep(const AStep, AErrorMessage: string;
  const AElapsedMilliseconds: QWord; const ARequests: Integer;
  const ARequestLines: string): string;
begin
  Result := Format('%s: client error "%s" after %d ms; the recorder saw %d ' +
    'request(s) [%s]', [AStep, AErrorMessage, AElapsedMilliseconds,
    ARequests, ARequestLines]);
end;

{ Whether the recorder's request lines include a fetch of one of the
  loopback-AIA leaf's own URLs (/issuer.crt, /ocsp, /leaf.crl), so that an
  unrelated local connection to the recorder cannot pass for one. }
function RequestsNameLeafURL(const ARequestLines: string): Boolean;
begin
  Result := Contains(ARequestLines, ' /issuer.crt ') or
    Contains(ARequestLines, ' /ocsp') or
    Contains(ARequestLines, ' /leaf.crl ');
end;

{$IFDEF DARWIN}
function NetworkFetchName(
  const ASetting: TTransportSecurityTestNetworkFetch): string;
begin
  Result := '';
  case ASetting of
    tstnfNotEvaluated: Result := 'not evaluated';
    tstnfUnreadable: Result := 'unreadable';
    tstnfDisabled: Result := 'fetch disabled';
    tstnfAllowed: Result := 'fetch allowed';
  end;
end;

{ The network-fetch settings the latest client trust evaluation's passes
  evaluated with, labelled with the step, so that a failure names both. }
function DescribeTrustPasses(const AStep: string): string;
var
  AnchorPass, FallbackPass: TTransportSecurityTestNetworkFetch;
begin
  TransportSecurityTestSecureTransportTrustPasses(AnchorPass, FallbackPass);
  Result := Format('%s: anchor pass %s, fallback %s', [AStep,
    NetworkFetchName(AnchorPass), NetworkFetchName(FallbackPass)]);
end;
{$ENDIF}

{ ── tests ────────────────────────────────────────────────────────── }

{$IFDEF UNIX}
type
  TInterruptClient = class(TThread)
    Target: TThreadID;
    procedure Execute; override;
  end;

var
  SignalCount: LongInt;

function SignalThread(AThread: TThreadID; ASignal: cint): cint; cdecl;
  external 'c' name 'pthread_kill';

procedure CountSignal(ASignal: cint); cdecl;
begin
  InterlockedIncrement(SignalCount);
end;

{ Return cleanup errors so a failure in the read keeps its own diagnostic. }
function StopInterrupts(AInterrupt: TInterruptClient;
  var APrevious: SigActionRec): string;
var
  Started: QWord;
begin
  AInterrupt.Terminate;
  Started := GetTickCount64;
  while not AInterrupt.Finished do
  begin
    { Never join an active thread or restore the default action while
      a signal can still be in flight. }
    if GetTickCount64 - Started >= STEP_TIMEOUT_MILLISECONDS then
      Exit('signal sender did not finish');
    Sleep(1);
  end;
  AInterrupt.WaitFor;
  AInterrupt.Free;
  if fpSigAction(SIGUSR1, @APrevious, nil) <> 0 then
    Exit('cannot restore previous signal handler');
  Result := '';
end;

procedure TInterruptClient.Execute;
begin
  while not Terminated do
  begin
    Sleep(15);
    if not Terminated then
      SignalThread(Target, SIGUSR1);
  end;
end;
{$ENDIF}

procedure CheckTimedExchange(const AServerTiming: TLoopbackTiming;
  const AClientTiming: TClientTiming);
var
  Server: TLoopbackTLSServer;
  Peer: TBytes;
  Response: AnsiString;
  TimedOut: Boolean;
  Started, Elapsed: QWord;
  {$IFDEF UNIX}
  Action, Previous: SigActionRec;
  Interrupt: TInterruptClient;
  CleanupError: string;
  {$ENDIF}
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE], False, AServerTiming);
  try
    {$IFDEF UNIX}
    FillChar(Action, SizeOf(Action), 0);
    Action.sa_handler := SigActionHandler(@CountSignal);
    { No SA_RESTART. Target just the client, leaving the fixture alone. }
    if fpSigAction(SIGUSR1, @Action, @Previous) <> 0 then
      raise Exception.Create('cannot install test signal handler');
    SignalCount := 0;
    Interrupt := TInterruptClient.Create(True);
    Interrupt.Target := GetCurrentThreadID;
    Interrupt.Start;
    try
    {$ENDIF}
      Started := GetTickCount64;
      TimedOut := False;
      try
        Response := ClientExchange(Server.Port, 'localhost',
          AnchorsOnly(TEST_ROOT_PATH), Peer, AClientTiming,
          AServerTiming = ltInterruptedWrite);
      except
        on E: ETransportSecurityTimeout do
          TimedOut := True;
      end;
      Elapsed := GetTickCount64 - Started;
    {$IFDEF UNIX}
    finally
      CleanupError := StopInterrupts(Interrupt, Previous);
    end;
    if CleanupError <> '' then
      raise Exception.Create(CleanupError);
    Expect<Boolean>(SignalCount >= 2).ToBe(True);
    {$ENDIF}
    Expect<Boolean>(TimedOut).ToBe(AClientTiming = ctBounded);
    if TimedOut then
      Expect<Boolean>((Elapsed >= OPENING_BUDGET_MS - 20) and
        (Elapsed < OPENING_BUDGET_MS + 2000)).ToBe(True)
    else
    begin
      Expect<string>(string(Response)).ToBe(OK_RESPONSE);
      Expect<Boolean>(Length(Peer) > 0).ToBe(True);
      Expect<Boolean>(Elapsed > OPENING_BUDGET_MS).ToBe(True);
    end;
    if AServerTiming in [ltSplitReply, ltInterruptedWrite] then
    begin
      Server.Join;
      Expect<Boolean>(Server.Outcome(0).HandshakeSucceeded).ToBe(True);
      Expect<Boolean>(Server.Outcome(0).ReplySplitAt >= Started).ToBe(True);
      if TimedOut then
        Expect<Boolean>(Server.Outcome(0).ReplySplitAt <
          Started + Elapsed).ToBe(True)
      else
        Expect<string>(Server.Outcome(0).Error).ToBe('');
    end;
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestSilentHandshake;
begin
  CheckTimedExchange(ltSilent, ctBounded);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestBoundedOpeningExchange;
begin
  CheckTimedExchange(ltSplitReply, ctBounded);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestClearedHandshakeDeadline;
begin
  CheckTimedExchange(ltSplitReply, ctHandshakeOnly);
end;

{$IFDEF UNIX}
procedure TTransportSecurityClientOptionsE2ETests.TestInterruptedBlockingSession;
begin
  CheckTimedExchange(ltInterruptedWrite, ctBlocking);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestInterruptedRequestDeadline;
begin
  CheckTimedExchange(ltInterruptedWrite, ctRequest);
end;

function SetThreadMask(AHow: cint; ASet, APrevious: PSigSet): cint; cdecl;
  external 'c' name 'pthread_sigmask';

function WaitWithMask(ACount: cint; ARead, AWrite, AExcept: Pointer;
  ATimeout: PTimeSpec; AMask: PSigSet): cint; cdecl;
  external 'c' name 'pselect';

var
  WaitBudgets: array[1..3] of Integer;
  WaitCount: Integer;

function InterruptFirstTwoWaits(const ARemaining: Integer;
  out AReady: Integer): Boolean;
var
  Blocked, Previous: TSigSet;
  Timeout: TTimeSpec;
  WaitError: Integer;
begin
  if WaitCount = High(WaitBudgets) then Exit(False);
  Inc(WaitCount);
  WaitBudgets[WaitCount] := ARemaining;
  if WaitCount = High(WaitBudgets) then Exit(False);

  { Spend a measurable part of the budget. Queue a signal on this thread
    while blocked, then let pselect atomically unblock it on entry. No
    other thread has to run inside the 250 ms read. }
  Sleep(5);
  fpSigEmptySet(Blocked);
  fpSigAddSet(Blocked, SIGUSR1);
  if SetThreadMask(SIG_BLOCK, @Blocked, @Previous) <> 0 then
    raise Exception.Create('cannot block the test signal');
  try
    if fpSigIsMember(Previous, SIGUSR1) <> 0 then
      raise Exception.Create('test signal was already blocked');
    if SignalThread(GetCurrentThreadID, SIGUSR1) <> 0 then
      raise Exception.Create('cannot queue the test signal');
    Timeout.tv_sec := ARemaining div 1000;
    Timeout.tv_nsec := (ARemaining mod 1000) * 1000000;
    AReady := WaitWithMask(0, nil, nil, nil, @Timeout, @Previous);
    WaitError := fpgetCerrno;
  finally
    if SetThreadMask(SIG_SETMASK, @Previous, nil) <> 0 then
      raise Exception.Create('cannot restore signal mask');
  end;
  if (AReady <> -1) or (WaitError <> ESysEINTR) then
    raise Exception.CreateFmt('wait returned %d, errno %d', [AReady, WaitError]);
  { The transport checks the RTL errno, which can differ from libc's. }
  fpSetErrno(WaitError);
  Result := True;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestBoundedReadRetriesSignalsWithinBudget;
var
  Action, Previous: SigActionRec;
  Buffer: array[0..255] of Byte;
  Chunk: AnsiString;
  Connection: TTransportSecurityConnection;
  Elapsed, Started: QWord;
  Restored: Boolean;
  ReadCount: Integer;
  DuringRead, Flags: LongInt;
  Received: AnsiString;
  Server: TLoopbackTLSServer;
  Socket: TSocket;
  TimedOut: Boolean;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE], False, ltHeldSplit);
  try
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      StartBoundedTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH), STEP_TIMEOUT_MILLISECONDS);
      try
        TransportSecurityClearDeadline(Connection);
        Chunk := 'GO';
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        Server.WaitForSplitPrefix;

        FillChar(Action, SizeOf(Action), 0);
        Action.sa_handler := SigActionHandler(@CountSignal);
        if fpSigAction(SIGUSR1, @Action, @Previous) <> 0 then
          raise Exception.Create('cannot install test signal handler');
        SignalCount := 0;
        WaitCount := 0;
        TransportSecurityTestWait := InterruptFirstTwoWaits;
        try
          Started := GetTickCount64;
          ReadCount := TransportSecurityReadBounded(Connection, Buffer,
            Length(Buffer), 250, TimedOut);
          Elapsed := GetTickCount64 - Started;
          DuringRead := InterlockedCompareExchange(SignalCount, 0, 0);
        finally
          TransportSecurityTestWait := nil;
          Restored := fpSigAction(SIGUSR1, @Previous, nil) = 0;
          Server.ReleaseTail;
        end;
        if not Restored then Fail('cannot restore previous signal handler');
        if WaitCount <> High(WaitBudgets) then
          Fail(Format('expected two interrupted waits and a poll, got %d waits',
            [WaitCount]));
        if (WaitBudgets[1] > 250) or (WaitBudgets[2] >= WaitBudgets[1]) or
           (WaitBudgets[3] >= WaitBudgets[2]) or (WaitBudgets[3] < 1) then
          Fail(Format('expected decreasing wait budgets, got %d, %d, %d',
            [WaitBudgets[1], WaitBudgets[2], WaitBudgets[3]]));
        if DuringRead < 2 then
          Fail(Format('expected at least two signals during the read, got %d',
            [DuringRead]));
        Expect<Integer>(ReadCount).ToBe(0);
        if not TimedOut then Fail('bounded read did not report a timeout');
        if (Elapsed < 220) or (Elapsed >= 1500) then
          Fail(Format('250 ms bounded read took %d ms', [Elapsed]));
        Flags := fpFcntl(Socket, F_GETFL, 0);
        if (Flags < 0) or ((Flags and O_NONBLOCK) <> 0) then
          Fail('bounded read did not restore blocking mode');

        Received := '';
        while Length(Received) < Length('RECOVERED-AFTER-SPLIT') do
        begin
          ReadCount := TransportSecurityReadBounded(Connection, Buffer,
            Length(Buffer), 3000, TimedOut);
          if TimedOut then Fail('retry timed out after the record was released');
          if ReadCount <= 0 then Fail('no plaintext on the retry');
          SetString(Chunk, PAnsiChar(@Buffer[0]), ReadCount);
          Received := Received + Chunk;
        end;
        Expect<string>(string(Received)).ToBe('RECOVERED-AFTER-SPLIT');
      finally
        CloseTransportSecurity(Connection);
      end;
    finally
      CloseTestSocket(Socket);
    end;
    Server.Join;
    Expect<string>(Server.Outcome(0).Error).ToBe('');
  finally
    Server.Free;
  end;
end;
{$ENDIF}

procedure TTransportSecurityClientOptionsE2ETests.TestBoundedReadDrainsBufferedPlaintextAndRecords;
var
  Buffer: array[0..4095] of Byte;
  Chunk, Received: AnsiString;
  Connection: TTransportSecurityConnection;
  Elapsed, Started: QWord;
  ReadCount: Integer;
  Server: TLoopbackTLSServer;
  Socket: TSocket;
  TimedOut: Boolean;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE], False, ltBufferedRecords);
  try
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      StartBoundedTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH), STEP_TIMEOUT_MILLISECONDS);
      try
        TransportSecurityClearDeadline(Connection);
        Chunk := 'GO';
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        { Let both encrypted records land in the kernel socket buffer before
          the first read so the TLS backend buffers the second record too. }
        Sleep(100);

        { Read only a 500-byte prefix of the 2000-byte first record so 1500
          bytes remain buffered as decrypted plaintext inside the TLS layer. }
        ReadCount := TransportSecurityReadBounded(Connection, Buffer, 500,
          2000, TimedOut);
        Expect<Boolean>(TimedOut).ToBe(False);
        Expect<Integer>(ReadCount).ToBe(500);
        SetString(Received, PAnsiChar(@Buffer[0]), ReadCount);

        { A 0 ms nonblocking poll must immediately drain the remaining buffered
          plaintext and the buffered second TLS record. }
        while Length(Received) < 2000 + Length('SECOND-RECORD') do
        begin
          ReadCount := TransportSecurityReadBounded(Connection, Buffer,
            Length(Buffer), 0, TimedOut);
          Expect<Boolean>(TimedOut).ToBe(False);
          Expect<Boolean>(ReadCount > 0).ToBe(True);
          SetString(Chunk, PAnsiChar(@Buffer[0]), ReadCount);
          Received := Received + Chunk;
        end;
        Expect<string>(string(Received)).ToBe(
          StringOfChar('A', 2000) + 'SECOND-RECORD');

        { With nothing left buffered or on the wire, a 0 ms poll returns
          immediately as timed out without losing session state. }
        Started := GetTickCount64;
        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 0, TimedOut);
        Elapsed := GetTickCount64 - Started;
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(True);
        Expect<Boolean>(Elapsed < 200).ToBe(True);
        {$IFDEF UNIX}
        Expect<Boolean>((fpFcntl(Socket, F_GETFL, 0) and O_NONBLOCK) = 0).ToBe(True);
        {$ENDIF}

        { Blocking write and unbounded read still work cleanly afterwards. }
        Chunk := 'DONE';
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        Received := '';
        while Length(Received) < Length('TAIL') do
        begin
          ReadCount := TransportSecurityRead(Connection, Buffer,
            Length(Buffer));
          Expect<Boolean>(ReadCount > 0).ToBe(True);
          SetString(Chunk, PAnsiChar(@Buffer[0]), ReadCount);
          Received := Received + Chunk;
        end;
        Expect<string>(string(Received)).ToBe('TAIL');

        { Clean peer close_notify reports EOF (0, TimedOut = False). }
        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 2000, TimedOut);
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(False);
      finally
        CloseTransportSecurity(Connection);
      end;
    finally
      CloseTestSocket(Socket);
    end;
    Server.Join;
    Expect<string>(Server.Outcome(0).Error).ToBe('');
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestBoundedReadPartialTimeoutRetryAndClear;
var
  Buffer: array[0..255] of Byte;
  Chunk, Received: AnsiString;
  Connection: TTransportSecurityConnection;
  Elapsed, Started: QWord;
  ReadCount: Integer;
  Server: TLoopbackTLSServer;
  Socket: TSocket;
  TimedOut: Boolean;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE], False, ltHeldSplit);
  try
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      { Also verifies StartTransportSecurity (no StartBoundedTransportSecurity)
        supports TransportSecurityReadBounded on a blocking socket. }
      StartTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH));
      try
        Chunk := 'GO';
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        Server.WaitForSplitPrefix;

        { First timeout after the server sent only two ciphertext bytes. }
        Started := GetTickCount64;
        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 150, TimedOut);
        Elapsed := GetTickCount64 - Started;
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(True);
        Expect<Boolean>((Elapsed >= 120) and (Elapsed < 1500)).ToBe(True);
        {$IFDEF UNIX}
        Expect<Boolean>((fpFcntl(Socket, F_GETFL, 0) and O_NONBLOCK) = 0).ToBe(True);
        {$ENDIF}

        { Nonblocking 0 ms poll while the record is still incomplete. }
        Started := GetTickCount64;
        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 0, TimedOut);
        Elapsed := GetTickCount64 - Started;
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(True);
        Expect<Boolean>(Elapsed < 200).ToBe(True);

        { Second successive timeout must preserve partial TLS bytes. }
        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 150, TimedOut);
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(True);

        { Retry succeeds once the peer sends the rest of the split record. }
        Server.ReleaseTail;
        Received := '';
        while Length(Received) < Length('RECOVERED-AFTER-SPLIT') do
        begin
          ReadCount := TransportSecurityReadBounded(Connection, Buffer,
            Length(Buffer), 3000, TimedOut);
          Expect<Boolean>(TimedOut).ToBe(False);
          Expect<Boolean>(ReadCount > 0).ToBe(True);
          SetString(Chunk, PAnsiChar(@Buffer[0]), ReadCount);
          Received := Received + Chunk;
        end;
        Expect<string>(string(Received)).ToBe('RECOVERED-AFTER-SPLIT');

        { Subsequent blocking write and unbounded read still work cleanly. }
        Chunk := 'CLIENT-ACK';
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        Received := '';
        while Length(Received) < Length('FINAL-OK') do
        begin
          ReadCount := TransportSecurityRead(Connection, Buffer,
            Length(Buffer));
          Expect<Boolean>(ReadCount > 0).ToBe(True);
          SetString(Chunk, PAnsiChar(@Buffer[0]), ReadCount);
          Received := Received + Chunk;
        end;
        Expect<string>(string(Received)).ToBe('FINAL-OK');

        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 2000, TimedOut);
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(False);
      finally
        CloseTransportSecurity(Connection);
      end;
    finally
      CloseTestSocket(Socket);
    end;
    Server.Join;
    Expect<string>(Server.Outcome(0).Error).ToBe('');
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestBoundedReadRaisesOnCorruptCiphertext;
var
  Buffer: array[0..255] of Byte;
  Chunk: AnsiString;
  Connection: TTransportSecurityConnection;
  Failed: Boolean;
  Server: TLoopbackTLSServer;
  Socket: TSocket;
  TimedOut: Boolean;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE], False, ltCorruptRecord);
  try
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      StartTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH));
      try
        Chunk := 'GO';
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        Failed := False;
        TimedOut := True;
        try
          TransportSecurityReadBounded(Connection, Buffer, Length(Buffer),
            2000, TimedOut);
        except
          on E: ETransportSecurityTimeout do
            raise Exception.Create('corrupt ciphertext reported timeout');
          on E: ETransportSecurityError do
            Failed := True;
        end;
        Expect<Boolean>(Failed).ToBe(True);
        Expect<Boolean>(TimedOut).ToBe(False);
        {$IFDEF UNIX}
        Expect<Boolean>((fpFcntl(Socket, F_GETFL, 0) and O_NONBLOCK) = 0).ToBe(True);
        {$ENDIF}
      finally
        CloseTransportSecurity(Connection);
      end;
    finally
      CloseTestSocket(Socket);
    end;
    Server.Join;
    Expect<string>(Server.Outcome(0).Error).ToBe('');
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestBoundedReadDistinguishesCleanCloseFromTruncatedEof;
  procedure CheckEofCase(const ATiming: TLoopbackTiming;
    const AExpectCleanClose: Boolean);
  var
    Buffer: array[0..255] of Byte;
    Chunk: AnsiString;
    Connection: TTransportSecurityConnection;
    Failed: Boolean;
    ReadCount: Integer;
    Server: TLoopbackTLSServer;
    Socket: TSocket;
    TimedOut: Boolean;
  begin
    Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
      [OK_RESPONSE], False, ATiming);
    try
      FillChar(Connection, SizeOf(Connection), 0);
      Socket := ConnectLoopback(Server.Port);
      try
        StartTransportSecurity(Connection, Socket, 'localhost',
          AnchorsOnly(TEST_ROOT_PATH));
        try
          Chunk := 'GO';
          Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
            Length(Chunk))).ToBe(Length(Chunk));
          if AExpectCleanClose then
          begin
            ReadCount := TransportSecurityReadBounded(Connection, Buffer,
              Length(Buffer), 2000, TimedOut);
            Expect<Integer>(ReadCount).ToBe(0);
            Expect<Boolean>(TimedOut).ToBe(False);
            { Repeated bounded read after authenticated close_notify stays clean EOF. }
            ReadCount := TransportSecurityReadBounded(Connection, Buffer,
              Length(Buffer), 500, TimedOut);
            Expect<Integer>(ReadCount).ToBe(0);
            Expect<Boolean>(TimedOut).ToBe(False);
          end
          else
          begin
            Failed := False;
            TimedOut := True;
            try
              TransportSecurityReadBounded(Connection, Buffer, Length(Buffer),
                2000, TimedOut);
            except
              on E: ETransportSecurityTimeout do
                raise Exception.Create('unauthenticated EOF reported timeout');
              on E: ETransportSecurityError do
                Failed := True;
            end;
            Expect<Boolean>(Failed).ToBe(True);
            Expect<Boolean>(TimedOut).ToBe(False);
          end;
          {$IFDEF UNIX}
          Expect<Boolean>((fpFcntl(Socket, F_GETFL, 0) and O_NONBLOCK) = 0).ToBe(True);
          {$ENDIF}
        finally
          CloseTransportSecurity(Connection);
        end;
      finally
        CloseTestSocket(Socket);
      end;
      Server.Join;
      Expect<string>(Server.Outcome(0).Error).ToBe('');
    finally
      Server.Free;
    end;
  end;
begin
  CheckEofCase(ltCleanCloseOnly, True);
  CheckEofCase(ltEofWithoutCloseNotify, False);
  CheckEofCase(ltTruncatedHeaderEof, False);
  CheckEofCase(ltTruncatedBodyEof, False);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestBoundedReadBoundsContinuousWireProgressAndRecovers;
var
  Buffer: array[0..255] of Byte;
  Chunk, Expected, Received: AnsiString;
  Connection: TTransportSecurityConnection;
  Elapsed: QWord;
  ReadCount: Integer;
  Server: TLoopbackTLSServer;
  Socket: TSocket;
  StartedAt: QWord;
  TimedOut: Boolean;
begin
  Expected := AnsiString('TRICKLED-PAYLOAD-COMPLETE-' + StringOfChar('X', 64));
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE], False, ltTrickleProgress);
  try
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      StartTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH));
      try
        Chunk := 'GO';
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));

        StartedAt := GetTickCount64;
        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 180, TimedOut);
        Elapsed := GetTickCount64 - StartedAt;
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(True);
        Expect<Boolean>(Elapsed < 400).ToBe(True);

        Received := '';
        while Length(Received) < Length(Expected) do
        begin
          ReadCount := TransportSecurityReadBounded(Connection, Buffer,
            Length(Buffer), 5000, TimedOut);
          Expect<Boolean>(TimedOut).ToBe(False);
          Expect<Boolean>(ReadCount > 0).ToBe(True);
          SetString(Chunk, PAnsiChar(@Buffer[0]), ReadCount);
          Received := Received + Chunk;
        end;
        Expect<string>(string(Received)).ToBe(string(Expected));

        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 5000, TimedOut);
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(False);
      finally
        CloseTransportSecurity(Connection);
      end;
    finally
      CloseTestSocket(Socket);
    end;
    Server.Join;
    Expect<string>(Server.Outcome(0).Error).ToBe('');
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestBoundedReadBoundsNativeLoopsAndPollBudget;
var
  Buffer: array[0..255] of Byte;
  Chunk, Expected, Received: AnsiString;
  Connection: TTransportSecurityConnection;
  ReadCount: Integer;
  Server: TLoopbackTLSServer;
  Socket: TSocket;
  TimedOut: Boolean;
begin
  {$IFDEF DARWIN}
  Expected := AnsiString(StringOfChar('P', 128));
  {$ELSE}
  Expected := 'AFTER-POLL-BUDGET-RECOVERY';
  {$ENDIF}
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE], False, ltPollBudgetBurst);
  try
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      StartTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH));
      try
        Chunk := 'GO';
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        { Wait until the full ciphertext burst is resident in the kernel
          receive buffer so the 0 ms poll exercises budget exhaustion without
          ever observing EAGAIN. }
        Sleep(100);

        {$IFDEF DARWIN}
        TransportSecurityTestSetSecureTransportMaxReadBytes(1);
        try
        {$ENDIF}
          ReadCount := TransportSecurityReadBounded(Connection, Buffer,
            Length(Buffer), 0, TimedOut);
          Expect<Integer>(ReadCount).ToBe(0);
          Expect<Boolean>(TimedOut).ToBe(True);
        {$IFDEF DARWIN}
        finally
          TransportSecurityTestSetSecureTransportMaxReadBytes(0);
        end;
        {$ENDIF}

        Received := '';
        while Length(Received) < Length(Expected) do
        begin
          ReadCount := TransportSecurityReadBounded(Connection, Buffer,
            Length(Buffer), 2000, TimedOut);
          Expect<Boolean>(TimedOut).ToBe(False);
          Expect<Boolean>(ReadCount > 0).ToBe(True);
          SetString(Chunk, PAnsiChar(@Buffer[0]), ReadCount);
          Received := Received + Chunk;
        end;
        Expect<string>(string(Received)).ToBe(string(Expected));

        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 2000, TimedOut);
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(False);
      finally
        CloseTransportSecurity(Connection);
      end;
    finally
      CloseTestSocket(Socket);
    end;
    Server.Join;
    Expect<string>(Server.Outcome(0).Error).ToBe('');
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestBoundedReadRejectsInvalidArgumentsAndActiveSessionDeadline;
var
  Buffer: array[0..255] of Byte;
  Chunk: AnsiString;
  Connection: TTransportSecurityConnection;
  ErrorText: string;
  {$IFDEF UNIX}
  Flags: LongInt;
  {$ELSE}
  PeekByte: Byte;
  PeekResult: Integer;
  {$ENDIF}
  ReadCount: Integer;
  Server: TLoopbackTLSServer;
  Socket: TSocket;
  TimedOut: Boolean;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE, OK_RESPONSE, OK_RESPONSE], False, ltNormal);
  try
    { 1. Active StartBoundedTransportSecurity deadline, negative timeout, and zero length. }
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      StartBoundedTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH), STEP_TIMEOUT_MILLISECONDS);
      try
        ErrorText := '';
        try
          TransportSecurityReadBounded(Connection, Buffer, Length(Buffer), 100,
            TimedOut);
        except
          on E: ETransportSecurityError do
            ErrorText := E.Message;
        end;
        Expect<Boolean>(Contains(ErrorText, 'session deadline')).ToBe(True);

        TransportSecurityClearDeadline(Connection);

        ErrorText := '';
        try
          TransportSecurityReadBounded(Connection, Buffer, Length(Buffer), -1,
            TimedOut);
        except
          on E: ETransportSecurityError do
            ErrorText := E.Message;
        end;
        Expect<Boolean>(Contains(ErrorText, 'non-negative')).ToBe(True);

        ReadCount := TransportSecurityReadBounded(Connection, Buffer, 0, 100,
          TimedOut);
        Expect<Integer>(ReadCount).ToBe(0);
        Expect<Boolean>(TimedOut).ToBe(False);

        Chunk := CLIENT_REQUEST;
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 2000, TimedOut);
        Expect<Boolean>(TimedOut).ToBe(False);
        Expect<Boolean>(ReadCount > 0).ToBe(True);
      finally
        CloseTransportSecurity(Connection);
      end;
    finally
      CloseTestSocket(Socket);
    end;

    { 2. Active whole-request deadline on a nonblocking socket (all platforms):
      rejected by the deadline guard without mutating socket blocking mode. }
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      SetTestSocketNonblocking(Socket);
      StartTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH),
        GetTickCount64 + STEP_TIMEOUT_MILLISECONDS, STEP_TIMEOUT_MILLISECONDS);
      try
        ErrorText := '';
        try
          TransportSecurityReadBounded(Connection, Buffer, Length(Buffer), 100,
            TimedOut);
        except
          on E: ETransportSecurityError do
            ErrorText := E.Message;
        end;
        Expect<Boolean>(Contains(ErrorText, 'session deadline')).ToBe(True);
        {$IFDEF UNIX}
        Expect<Boolean>((fpFcntl(Socket, F_GETFL, 0) and O_NONBLOCK) <> 0).ToBe(True);
        {$ELSE}
        PeekByte := 0;
        PeekResult := WinSock2.recv(Socket, PeekByte, 1, MSG_PEEK);
        Expect<Integer>(PeekResult).ToBe(SOCKET_ERROR);
        Expect<Integer>(WinSock2.WSAGetLastError).ToBe(WSAEWOULDBLOCK);
        {$ENDIF}

        Chunk := CLIENT_REQUEST;
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        ReadCount := TransportSecurityRead(Connection, Buffer, Length(Buffer));
        Expect<Boolean>(ReadCount > 0).ToBe(True);
      finally
        CloseTransportSecurity(Connection);
      end;
    finally
      CloseTestSocket(Socket);
    end;

    { 3. Unbounded StartTransportSecurity (no deadline): Unix rejects an
      already-nonblocking socket without changing its mode; every platform
      supports bounded reads on a blocking socket. }
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      StartTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH));
      try
        {$IFDEF UNIX}
        SetTestSocketNonblocking(Socket);
        ErrorText := '';
        try
          TransportSecurityReadBounded(Connection, Buffer, Length(Buffer), 100,
            TimedOut);
        except
          on E: ETransportSecurityError do
            ErrorText := E.Message;
        end;
        Expect<string>(ErrorText).ToBe('Expected a blocking TLS socket');
        Flags := fpFcntl(Socket, F_GETFL, 0);
        Expect<Boolean>((Flags and O_NONBLOCK) <> 0).ToBe(True);
        Expect<Boolean>(fpFcntl(Socket, F_SETFL, Flags and not O_NONBLOCK) >= 0).ToBe(True);
        {$ENDIF}

        Chunk := CLIENT_REQUEST;
        Expect<Integer>(TransportSecurityWrite(Connection, @Chunk[1],
          Length(Chunk))).ToBe(Length(Chunk));
        ReadCount := TransportSecurityReadBounded(Connection, Buffer,
          Length(Buffer), 2000, TimedOut);
        Expect<Boolean>(TimedOut).ToBe(False);
        Expect<Boolean>(ReadCount > 0).ToBe(True);
      finally
        CloseTransportSecurity(Connection);
      end;
    finally
      CloseTestSocket(Socket);
    end;
    Server.Join;
    Expect<string>(Server.Outcome(0).Error).ToBe('');
    Expect<string>(Server.Outcome(1).Error).ToBe('');
    Expect<string>(Server.Outcome(2).Error).ToBe('');
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestAnchorsOnlyVerifiesConfiguredCA;
var
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  Expect<string>(RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    AnchorsOnly(TEST_ROOT_PATH), False, Response, Peer, Served)).ToBe('');
  Expect<Boolean>(GetTickCount64 - StartedAt <
    OFFLINE_VERIFICATION_BUDGET_MILLISECONDS).ToBe(True);
  Expect<string>(string(Response)).ToBe(OK_RESPONSE);
  Expect<Boolean>(Served.HandshakeSucceeded).ToBe(True);
  Expect<string>(Served.Error).ToBe('');
end;

procedure TTransportSecurityClientOptionsE2ETests.TestAnchorsOnlyRejectsUnrelatedCA;
var
  ErrorMessage: string;
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  ErrorMessage := RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    AnchorsOnly(UNRELATED_ROOT_PATH), False, Response, Peer, Served);
  Expect<Boolean>(Contains(ErrorMessage, 'verification')).ToBe(True);
  Expect<string>(string(Response)).ToBe('');
  Expect<Boolean>(GetTickCount64 - StartedAt <
    OFFLINE_VERIFICATION_BUDGET_MILLISECONDS).ToBe(True);
end;

{ The client must reject the incomplete chain from the anchors alone,
  without trying the unreachable issuer, OCSP, or CRL URLs. Windows runs the
  equivalent check without a server (an SChannel server builds its own
  chain for the leaf, so it could fetch the URL itself). }
procedure TTransportSecurityClientOptionsE2ETests.TestAnchorsOnlyNeverFetchesUnreachableURLs;
{$IFNDEF MSWINDOWS}
var
  ErrorMessage: string;
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
  StartedAt: QWord;
{$ENDIF}
begin
  {$IFNDEF MSWINDOWS}
  StartedAt := GetTickCount64;
  ErrorMessage := RunExchange(UNREACHABLE_AIA_PKCS12_PATH, tsivPermissive,
    'localhost', AnchorsOnly(TEST_ROOT_PATH), False, Response, Peer, Served);
  Expect<Boolean>(Contains(ErrorMessage, 'verification')).ToBe(True);
  Expect<Boolean>(GetTickCount64 - StartedAt <
    OFFLINE_VERIFICATION_BUDGET_MILLISECONDS).ToBe(True);
  {$ENDIF}
end;

{ Observable retrieval over a real handshake: the server withholds the
  intermediate and the leaf's AIA, OCSP, and CRL URLs point at the local
  retrieval recorder. Anchors-only must reject it with zero requests. The
  positive control is system plus anchors, whose second evaluation restores
  Secure Transport's network fetching: on macOS the recorder then sees a
  fetch of one of the leaf's URLs, so the endpoint demonstrably detects
  retrieval. OpenSSL never fetches certificate URLs, so on Unix-not-Darwin
  both modes must show zero requests and no positive control is possible.
  Windows runs this server-less in TransportSecurity.Test (an SChannel
  server builds its own chain and could fetch the URL itself). }
procedure TTransportSecurityClientOptionsE2ETests.TestAnchorPassMakesNoObservableRetrieval;
{$IFNDEF MSWINDOWS}
var
  ErrorMessage: string;
  Peer: TBytes;
  Met: Boolean;
  Recorder: TRetrievalRecorder;
  RequestLines: string;
  Requests: Integer;
  Response: AnsiString;
  Served: TServedConnection;
  StartedAt: QWord;
{$ENDIF}
begin
  {$IFNDEF MSWINDOWS}
  Recorder := TRetrievalRecorder.Create(LOOPBACK_AIA_RECORDER);
  try
    StartedAt := GetTickCount64;
    ErrorMessage := RunExchange(LOOPBACK_AIA_PKCS12_PATH, tsivPermissive,
      'localhost', AnchorsOnly(TEST_ROOT_PATH), False, Response, Peer, Served);
    Requests := Recorder.Requests;
    Met := Contains(ErrorMessage, 'verification') and (Requests = 0);
    if not Met then
      Fail(DescribeRetrievalStep('anchors-only exchange', ErrorMessage,
        GetTickCount64 - StartedAt, Requests, Recorder.Describe));
    Expect<Boolean>(Met).ToBe(True);

    StartedAt := GetTickCount64;
    ErrorMessage := RunExchange(LOOPBACK_AIA_PKCS12_PATH, tsivPermissive,
      'localhost', SystemAndAnchors(TEST_ROOT_PATH), False, Response, Peer,
      Served);
    Requests := Recorder.Requests;
    RequestLines := Recorder.Describe;
    {$IFDEF DARWIN}
    { A recorded request line implies a counted connection. }
    Met := (ErrorMessage <> '') and RequestsNameLeafURL(RequestLines);
    {$ELSE}
    Met := (ErrorMessage <> '') and (Requests = 0);
    {$ENDIF}
    if not Met then
      Fail(DescribeRetrievalStep('system-plus-anchors exchange', ErrorMessage,
        GetTickCount64 - StartedAt, Requests, RequestLines));
    Expect<Boolean>(Met).ToBe(True);
  finally
    Recorder.Free;
  end;
  {$ENDIF}
end;

{ The macOS proof that does not depend on trustd's fetch policy: the
  client seam reads the network-fetch setting back from the SecTrust each
  pass evaluates, just before it evaluates. The anchor pass must evaluate
  with fetching disabled whether it accepts or rejects and in both trust
  modes. Neither mode may reach the fallback once the anchor pass accepts,
  anchors-only never reaches it, and the system-plus-anchors fallback must
  evaluate with fetching allowed, as ADR-0050 allows. Should trustd stop
  fetching from the recorder, this case and the recorder's zero-request
  assertion remain the proof. }
procedure TTransportSecurityClientOptionsE2ETests.TestAnchorPassEvaluatesWithNetworkFetchDisabled;
{$IFDEF DARWIN}
var
  ErrorMessage: string;
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
{$ENDIF}
begin
  {$IFDEF DARWIN}
  TransportSecurityTestResetSecureTransportTrustPasses;
  Expect<string>(RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    AnchorsOnly(TEST_ROOT_PATH), False, Response, Peer, Served)).ToBe('');
  Expect<string>(DescribeTrustPasses('accepting anchors-only')).ToBe(
    'accepting anchors-only: anchor pass fetch disabled, ' +
    'fallback not evaluated');

  TransportSecurityTestResetSecureTransportTrustPasses;
  ErrorMessage := RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    AnchorsOnly(UNRELATED_ROOT_PATH), False, Response, Peer, Served);
  Expect<Boolean>(Contains(ErrorMessage, 'verification')).ToBe(True);
  Expect<string>(DescribeTrustPasses('rejecting anchors-only')).ToBe(
    'rejecting anchors-only: anchor pass fetch disabled, ' +
    'fallback not evaluated');

  TransportSecurityTestResetSecureTransportTrustPasses;
  Expect<string>(RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    SystemAndAnchors(TEST_ROOT_PATH), False, Response, Peer, Served)).ToBe('');
  Expect<string>(DescribeTrustPasses('accepting system plus anchors')).ToBe(
    'accepting system plus anchors: anchor pass fetch disabled, ' +
    'fallback not evaluated');

  TransportSecurityTestResetSecureTransportTrustPasses;
  ErrorMessage := RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    SystemAndAnchors(UNRELATED_ROOT_PATH), False, Response, Peer, Served);
  Expect<Boolean>(Contains(ErrorMessage, 'verification')).ToBe(True);
  Expect<string>(DescribeTrustPasses('rejecting system plus anchors')).ToBe(
    'rejecting system plus anchors: anchor pass fetch disabled, ' +
    'fallback fetch allowed');
  {$ENDIF}
end;

procedure TTransportSecurityClientOptionsE2ETests.TestSystemAndAnchorsVerifiesConfiguredCA;
var
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  Expect<string>(RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    SystemAndAnchors(TEST_ROOT_PATH), False, Response, Peer, Served)).ToBe('');
  Expect<string>(string(Response)).ToBe(OK_RESPONSE);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestSystemAndAnchorsRejectsUnrelatedCA;
var
  ErrorMessage: string;
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  ErrorMessage := RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    SystemAndAnchors(UNRELATED_ROOT_PATH), False, Response, Peer, Served);
  Expect<Boolean>(Contains(ErrorMessage, 'verification')).ToBe(True);
  Expect<string>(string(Response)).ToBe('');
end;

procedure TTransportSecurityClientOptionsE2ETests.TestPeerCertificateIsServerLeaf;
var
  Idle: TTransportSecurityConnection;
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  FillChar(Idle, SizeOf(Idle), 0);
  Expect<Integer>(Length(TransportSecurityPeerCertificate(Idle))).ToBe(0);
  Expect<string>(RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    AnchorsOnly(TEST_ROOT_PATH), False, Response, Peer, Served)).ToBe('');
  Expect<Boolean>(Length(Peer) > 0).ToBe(True);
  Expect<Boolean>(SameBytes(Peer, LoadCertificateDER(SERVER_LEAF_PATH)))
    .ToBe(True);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestClientIdentitySatisfiesRequiringServer;
var
  ClientError: string;
  Options: TTransportSecurityClientOptions;
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  Options := ClientIdentityOptions;
  ClientError := RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    Options, True, Response, Peer, Served);
  { The server's record comes first: it carries the backend's reason. }
  Expect<string>(Served.Error).ToBe('');
  Expect<string>(ClientError).ToBe('');
  Expect<string>(string(Response)).ToBe(OK_RESPONSE);
  Expect<Boolean>(Served.HandshakeSucceeded).ToBe(True);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestRequiringServerRefusesAnonymousClient;
var
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  { Under TLS 1.3 the client finishes its handshake before the server
    judges the empty certificate, so the refusal can surface on the first
    read instead of in StartTransportSecurity. The server's record is the
    authoritative outcome either way. }
  RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost',
    AnchorsOnly(TEST_ROOT_PATH), True, Response, Peer, Served);
  Expect<Boolean>(Served.HandshakeSucceeded).ToBe(False);
  Expect<Boolean>(Served.Error <> '').ToBe(True);
  Expect<Boolean>(Response = OK_RESPONSE).ToBe(False);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestRequiringServerRefusesForeignClientIdentity;
var
  Options: TTransportSecurityClientOptions;
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  { The server validates the chain instead of accepting any certificate: a
    well-formed clientAuth identity from another hierarchy is refused. }
  Options := AnchorsOnly(TEST_ROOT_PATH);
  Options.ClientPkcs12 := LoadFileBytes(FOREIGN_CLIENT_PKCS12_PATH);
  Options.ClientPkcs12Passphrase := PKCS12_PASSPHRASE;
  RunExchange(SERVER_PKCS12_PATH, tsivStrict, 'localhost', Options, True,
    Response, Peer, Served);
  Expect<Boolean>(Served.HandshakeSucceeded).ToBe(False);
  Expect<Boolean>(Served.Error <> '').ToBe(True);
  Expect<Boolean>(Response = OK_RESPONSE).ToBe(False);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestInsecureSkipVerifyAcceptsSelfSignedServer;
var
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  Expect<string>(RunExchange(SELF_SIGNED_PKCS12_PATH, tsivPermissive,
    'localhost', InsecureOptions, False, Response, Peer, Served)).ToBe('');
  Expect<string>(string(Response)).ToBe(OK_RESPONSE);
  { The self-signed development identity is the test root itself. }
  Expect<Boolean>(SameBytes(Peer, LoadCertificateDER(TEST_ROOT_PATH)))
    .ToBe(True);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestSelfSignedServerFailsWithoutInsecureSkipVerify;
var
  ErrorMessage: string;
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  ErrorMessage := RunExchange(SELF_SIGNED_PKCS12_PATH, tsivPermissive,
    'localhost', DefaultTransportSecurityClientOptions, False, Response, Peer,
    Served);
  Expect<Boolean>(ErrorMessage <> '').ToBe(True);
  Expect<string>(string(Response)).ToBe('');
end;

procedure TTransportSecurityClientOptionsE2ETests.TestInsecureSkipVerifyAcceptsHostMismatch;
var
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  Expect<string>(RunExchange(SERVER_PKCS12_PATH, tsivStrict, MISMATCHED_HOST,
    InsecureOptions, False, Response, Peer, Served)).ToBe('');
  Expect<string>(string(Response)).ToBe(OK_RESPONSE);
end;

{ Observe the first ClientHello as received by our loopback server, before
  feeding the same bytes to the native TLS backend. Require a complete
  extensions vector so a missing capture cannot pass as "no server name". }
function ClientHelloServerName(const ARecords: TBytes): string;
var
  Hello: TBytes;
  RecordStart, RecordSize, Position, Size, ExtensionEnd, Kind: Integer;

  function TakeNumber(const ABytes: TBytes; var AOffset: Integer;
    const ACount: Integer): Integer;
  var
    I: Integer;
  begin
    if AOffset + ACount > Length(ABytes) then
      raise Exception.Create('truncated loopback ClientHello');
    Result := 0;
    for I := 1 to ACount do
    begin
      Result := Result * 256 + ABytes[AOffset];
      Inc(AOffset);
    end;
  end;

  procedure SkipVector(const AWidth: Integer);
  var
    Count: Integer;
  begin
    Count := TakeNumber(Hello, Position, AWidth);
    Inc(Position, Count);
  end;

  function ReadServerName: string;
  var
    DataSize, NameSize: Integer;
  begin
    DataSize := TakeNumber(Hello, Position, 2);
    if (DataSize < 6) or (Position + DataSize > ExtensionEnd) then
      raise Exception.Create('invalid server name extension length');
    if TakeNumber(Hello, Position, 2) <> DataSize - 2 then
      raise Exception.Create('invalid server name list length');
    if TakeNumber(Hello, Position, 1) <> 0 then
      raise Exception.Create('expected a DNS host name');
    NameSize := TakeNumber(Hello, Position, 2);
    if NameSize <> DataSize - 5 then
      raise Exception.Create('expected a single non-empty server name');
    SetString(Result, PAnsiChar(@Hello[Position]), NameSize);
    Inc(Position, NameSize);
  end;

begin
  RecordStart := 0;
  Hello := nil;
  repeat
    if TakeNumber(ARecords, RecordStart, 1) <> 22 then
      raise Exception.Create('expected a loopback handshake record');
    Inc(RecordStart, 2);
    RecordSize := TakeNumber(ARecords, RecordStart, 2);
    if RecordStart + RecordSize > Length(ARecords) then
      raise Exception.Create('incomplete loopback handshake record');
    Hello := Concat(Hello, Copy(ARecords, RecordStart, RecordSize));
    Inc(RecordStart, RecordSize);
    Position := 1;
  until (Length(Hello) >= 4) and
    (TakeNumber(Hello, Position, 3) + 4 <= Length(Hello));
  if Hello[0] <> 1 then
    raise Exception.Create('expected a ClientHello');
  Position := 1;
  Size := TakeNumber(Hello, Position, 3);
  Inc(Position, 34); { legacy_version and random }
  SkipVector(1); { session ID }
  SkipVector(2); { cipher suites }
  SkipVector(1); { compression methods }
  ExtensionEnd := TakeNumber(Hello, Position, 2);
  Inc(ExtensionEnd, Position);
  if ExtensionEnd <> Size + 4 then
    raise Exception.Create('unexpected ClientHello extensions length');
  Result := '';
  while Position < ExtensionEnd do
  begin
    Kind := TakeNumber(Hello, Position, 2);
    if Kind <> 0 then
      SkipVector(2)
    else if Result <> '' then
      raise Exception.Create('duplicate server name extension')
    else
      Result := ReadServerName;
  end;
  if Position <> ExtensionEnd then
    raise Exception.Create('truncated ClientHello extension');
end;

procedure TTransportSecurityClientOptionsE2ETests.TestServerNameAndIPIdentity;
const
  IdentityRoot = 'packages/httpclient/tests/fixtures/';
var
  Options: TTransportSecurityClientOptions;

  procedure CheckExchange(const AIdentity, AHost: string;
    const AExpectServerName, AExpectedSuccess: Boolean);
  var
    ErrorMessage: string;
    Peer: TBytes;
    Response: AnsiString;
    Served: TServedConnection;
  begin
    ErrorMessage := RunExchange(AIdentity, tsivStrict, AHost, Options,
      False, Response, Peer, Served);
    if AExpectedSuccess then
    begin
      Expect<string>(ErrorMessage).ToBe('');
      Expect<Boolean>(Served.HandshakeSucceeded).ToBe(True);
    end
    else
    begin
      Expect<Boolean>(Contains(ErrorMessage, 'verification')).ToBe(True);
      Expect<string>(string(Response)).ToBe('');
    end;
    if AExpectServerName then
      Expect<string>(ClientHelloServerName(Served.HandshakeRecords)).ToBe(AHost)
    else
      Expect<string>(ClientHelloServerName(Served.HandshakeRecords)).ToBe('');
  end;

  procedure CheckInvalidHost(const AHost: string);
  var
    Connection: TTransportSecurityConnection;
    ErrorMessage: string;
  begin
    { Invalid numeric text must be rejected before any socket I/O. }
    ErrorMessage := '';
    try
      StartTransportSecurity(Connection, INVALID_TEST_SOCKET, AHost);
    except
      on E: ETransportSecurityError do ErrorMessage := E.Message;
    end;
    Expect<string>(ErrorMessage).ToBe('Invalid TLS server name or IP address');
  end;

begin
  CheckInvalidHost('');
  CheckInvalidHost('010.0.0.1');
  CheckInvalidHost('127.1');
  CheckInvalidHost('2130706433');
  CheckInvalidHost('0x7f.0.0.1');
  CheckInvalidHost('0X7F.1');
  Options := AnchorsOnly(TEST_ROOT_PATH);
  CheckExchange(SERVER_PKCS12_PATH, 'localhost', True, True);
  CheckExchange(IdentityRoot + 'ipv4.p12', '127.0.0.1', False, True);
  CheckExchange(IdentityRoot + 'ipv6.p12', '::1', False, True);
  CheckExchange(IdentityRoot + 'ipv6.p12', '[::1]', False, True);
  CheckExchange(IdentityRoot + 'ipv6.p12', '0:0:0:0:0:0:0:1', False, True);
  CheckExchange(IdentityRoot + 'ipv4.p12', '127.0.0.2', False, False);
  CheckExchange(IdentityRoot + 'ipv4.p12', '::ffff:127.0.0.1', False, False);
  { The IP-only leaf also has CN=localhost. Use a distinct DNS name so
    the result is independent of each backend's common-name fallback. }
  CheckExchange(IdentityRoot + 'ipv4.p12', MISMATCHED_HOST, True, False);
  CheckExchange(IdentityRoot + 'ipv4.p12', '0x7f.example', True, False);
  CheckExchange(IdentityRoot + 'numeric-dns.p12', '127.0.0.1', False, False);
  Options := DefaultTransportSecurityClientOptions;
  CheckExchange(IdentityRoot + 'ipv4.p12', '127.0.0.1', False, False);
  Options.InsecureSkipVerify := True;
  CheckExchange(IdentityRoot + 'ipv4.p12', '::1', False, True);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHostMismatchFailsVerification;
var
  ErrorMessage: string;
  Peer: TBytes;
  Response: AnsiString;
  Served: TServedConnection;
begin
  { The chain is trusted, so only the host name can fail. }
  ErrorMessage := RunExchange(SERVER_PKCS12_PATH, tsivStrict, MISMATCHED_HOST,
    AnchorsOnly(TEST_ROOT_PATH), False, Response, Peer, Served);
  Expect<Boolean>(Contains(ErrorMessage, 'verification')).ToBe(True);
  Expect<string>(string(Response)).ToBe('');
end;

function BodyText(const AResponse: THTTPResponse): string;
var
  Text: AnsiString;
begin
  Text := '';
  if Length(AResponse.Body) > 0 then
    SetString(Text, PAnsiChar(@AResponse.Body[0]), Length(AResponse.Body));
  Result := string(Text);
end;

function HTTPSOptions(const ATLS: TTransportSecurityClientOptions):
  THTTPRequestOptions;
begin
  Result := DefaultHTTPRequestOptions;
  Result.RequestTimeoutMilliseconds := STEP_TIMEOUT_MILLISECONDS;
  Result.ConnectAddress := '127.0.0.1';
  Result.TLS := ATLS;
end;

{ Runs HTTPGet against a server that expects one connection and returns the
  EHTTPError message ('' on success) and the number of connections the
  server accepted. }
function HTTPClientErrorAndConnections(
  const ATLS: TTransportSecurityClientOptions; out AAccepted: Integer):
  string;
var
  Server: TLoopbackTLSServer;
begin
  Result := '';
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE]);
  try
    try
      HTTPGet('https://localhost:' + IntToStr(Server.Port) + '/', nil,
        HTTPSOptions(ATLS));
    except
      on E: EHTTPError do
        Result := E.Message;
    end;
    { Give a stray connection time to land before counting. }
    Sleep(100);
    AAccepted := Server.Served;
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientTrustsPrivateCA;
var
  Response: THTTPResponse;
  Server: TLoopbackTLSServer;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE]);
  try
    Response := HTTPGet('https://localhost:' + IntToStr(Server.Port) + '/',
      nil, HTTPSOptions(AnchorsOnly(TEST_ROOT_PATH)));
    Server.Join;
    { The socket is pinned to 127.0.0.1. The certificate covers both names,
      so a successful response alone cannot prove which one HTTP used. }
    Expect<string>(ClientHelloServerName(Server.Outcome(0).HandshakeRecords))
      .ToBe('localhost');
    Expect<Integer>(Response.StatusCode).ToBe(200);
    Expect<string>(BodyText(Response)).ToBe(RESPONSE_BODY);
  finally
    Server.Free;
  end;
end;

{ What a connection pool relies on: whether an idle TLS connection can take the
  next request. A pool itself keeps no connection with options of its own, which
  the test's private CA needs. }
procedure TTransportSecurityClientOptionsE2ETests.TestConnectionServesTwoRequests;
const
  REQUEST = 'GET / HTTP/1.1'#13#10'Host: localhost'#13#10#13#10;
  RESPONSE = 'HTTP/1.1 200 OK'#13#10'Content-Length: 2'#13#10#13#10 +
    RESPONSE_BODY;
  REQUEST_COUNT = 2;
var
  Buffer: array[0..Length(RESPONSE) - 1] of Byte;
  Chunk, Received: AnsiString;
  Connection: THTTPConnection;
  Count, I: Integer;
  Limits: THTTPRequestLimits;
  Server: TLoopbackTLSServer;
begin
  Connection := nil;
  Limits := nil;
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [RESPONSE], False, ltTwoAnswers);
  try
    Limits := THTTPRequestLimits.Create(STEP_TIMEOUT_MILLISECONDS, nil);
    Connection := OpenHTTPConnection(ResolveHTTPHost('127.0.0.1'),
      'localhost', Server.Port, Limits);
    Connection.Secure('localhost', AnchorsOnly(TEST_ROOT_PATH), nil, Limits);
    for I := 1 to REQUEST_COUNT do
    begin
      Connection.Send(BytesOf(REQUEST), Limits);
      { The rest of the record stays in the TLS layer, where the socket does
        not show it. }
      Expect<Integer>(Connection.Receive(Buffer[0..0], Limits)).ToBe(1);
      Expect<Boolean>(Connection.IsQuiet).ToBe(False);
      SetString(Received, PAnsiChar(@Buffer[0]), 1);
      while Length(Received) < Length(RESPONSE) do
      begin
        Count := Connection.Receive(Buffer, Limits);
        if Count = 0 then
          Break;
        SetString(Chunk, PAnsiChar(@Buffer[0]), Count);
        Received := Received + Chunk;
      end;
      Expect<string>(string(Received)).ToBe(RESPONSE);
      if I < REQUEST_COUNT then
        Expect<Boolean>(Connection.IsQuiet).ToBe(True);
    end;
    Server.Join;
    Expect<Boolean>(Connection.IsQuiet).ToBe(False);
  finally
    Connection.Free;
    Limits.Free;
    Server.Free;
  end;
end;

{ The class HTTPGet raises for AURL against one loopback TLS server, or ''
  on success. }
function HTTPClientFailureClass(const AURL: string;
  const ATLS: TTransportSecurityClientOptions): string;
var
  Server: TLoopbackTLSServer;
begin
  Result := '';
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE]);
  try
    try
      HTTPGet(StringReplace(AURL, '{port}', IntToStr(Server.Port), []), nil,
        HTTPSOptions(ATLS));
    except
      on E: EHTTPError do
        Result := E.ClassName;
    end;
    Server.Join;
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientClassifiesVerificationFailures;
var
  Failure: string;
  Listener: TSocket;
  Port: Word;
begin
  { A refused peer is EHTTPTLSVerificationError on every backend: the
    option-less client (the test PKI is in no system store), anchors from
    another hierarchy, and a trusted chain for another host name. }
  Expect<string>(HTTPClientFailureClass('https://localhost:{port}/',
    DefaultTransportSecurityClientOptions)).ToBe('EHTTPTLSVerificationError');
  Expect<string>(HTTPClientFailureClass('https://localhost:{port}/',
    AnchorsOnly(UNRELATED_ROOT_PATH))).ToBe('EHTTPTLSVerificationError');
  Expect<string>(HTTPClientFailureClass('https://' + MISMATCHED_HOST
    + ':{port}/', AnchorsOnly(TEST_ROOT_PATH))).ToBe('EHTTPTLSVerificationError');
  { Other transport failures stay plain EHTTPError: a port that was just
    released refuses the connection. }
  Listener := CreateLoopbackListener(Port);
  CloseTestSocket(Listener);
  Failure := '';
  try
    HTTPGet('https://localhost:' + IntToStr(Port) + '/', nil,
      HTTPSOptions(AnchorsOnly(TEST_ROOT_PATH)));
  except
    on E: EHTTPError do
      Failure := E.ClassName;
  end;
  Expect<string>(Failure).ToBe('EHTTPError');
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientSameOriginRedirectKeepsOptions;
var
  Response: THTTPResponse;
  Server: TLoopbackTLSServer;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [RedirectResponse('/next'), OK_RESPONSE]);
  try
    { ConnectAddress pins only the first hop; the relative redirect keeps
      the origin, resolves localhost, and must still trust the private CA. }
    Response := HTTPGet('https://localhost:' + IntToStr(Server.Port) + '/',
      nil, HTTPSOptions(AnchorsOnly(TEST_ROOT_PATH)));
    Server.Join;
    Expect<Integer>(Response.StatusCode).ToBe(200);
    Expect<Boolean>(Response.Redirected).ToBe(True);
    Expect<Boolean>(Server.Outcome(1).HandshakeSucceeded).ToBe(True);
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientCrossOriginRedirectDropsOptions;
var
  Failed: Boolean;
  Origin, Target: TLoopbackTLSServer;
begin
  Target := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE]);
  try
    Origin := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
      [RedirectResponse('https://localhost:' + IntToStr(Target.Port) + '/')]);
    try
      Failed := False;
      try
        HTTPGet('https://localhost:' + IntToStr(Origin.Port) + '/', nil,
          HTTPSOptions(AnchorsOnly(TEST_ROOT_PATH)));
      except
        on EHTTPError do
          Failed := True;
      end;
      Origin.Join;
      Target.Join;
      { The same private CA serves both ports; only the dropped anchors can
        make the second hop fail. The target never receives a request: its
        handshake fails, or (on backends that finish the handshake before
        judging the peer) the client closes before sending one. }
      Expect<Boolean>(Failed).ToBe(True);
      Expect<Boolean>(Origin.Outcome(0).HandshakeSucceeded).ToBe(True);
      Expect<Integer>(Target.Served).ToBe(1);
      Expect<Boolean>(Target.Outcome(0).Error <> '').ToBe(True);
    finally
      Origin.Free;
    end;
  finally
    Target.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientRejectsInvalidOptionsBeforeConnecting;
var
  ErrorMessage: string;
  Options: THTTPRequestOptions;
  Server: TLoopbackTLSServer;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE]);
  try
    Options := HTTPSOptions(DefaultTransportSecurityClientOptions);
    Options.TLS.TrustMode := tstmAnchorsOnly;
    ErrorMessage := '';
    try
      HTTPGet('https://localhost:' + IntToStr(Server.Port) + '/', nil,
        Options);
    except
      on E: EHTTPError do
        ErrorMessage := E.Message;
    end;
    Expect<Boolean>(Contains(ErrorMessage, 'anchors-only')).ToBe(True);
    Expect<Integer>(Server.Served).ToBe(0);
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientRejectsMalformedAnchorBeforeConnecting;
var
  Accepted: Integer;
  ErrorMessage: string;
  Options: TTransportSecurityClientOptions;
begin
  { An empty SEQUENCE passes the structural DER check; only a native parse
    rejects it. }
  Options := DefaultTransportSecurityClientOptions;
  SetLength(Options.TrustAnchors, 2);
  Options.TrustAnchors[0] := $30;
  Options.TrustAnchors[1] := $00;
  Options.TrustMode := tstmAnchorsOnly;
  ErrorMessage := HTTPClientErrorAndConnections(Options, Accepted);
  Expect<Boolean>(Contains(ErrorMessage, 'not a valid X.509 certificate'))
    .ToBe(True);
  Expect<Integer>(Accepted).ToBe(0);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientRejectsCorruptIdentityBeforeConnecting;
var
  Accepted: Integer;
  ErrorMessage: string;
  Options: TTransportSecurityClientOptions;
begin
  Options := ClientIdentityOptions;
  SetLength(Options.ClientPkcs12, Length(Options.ClientPkcs12) div 2);
  ErrorMessage := HTTPClientErrorAndConnections(Options, Accepted);
  Expect<Boolean>(ErrorMessage <> '').ToBe(True);
  Expect<Integer>(Accepted).ToBe(0);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientRejectsWrongPassphraseBeforeConnecting;
var
  Accepted: Integer;
  ErrorMessage: string;
  Options: TTransportSecurityClientOptions;
begin
  Options := ClientIdentityOptions;
  Options.ClientPkcs12Passphrase := 'not-the-passphrase';
  ErrorMessage := HTTPClientErrorAndConnections(Options, Accepted);
  Expect<Boolean>(Contains(ErrorMessage, 'passphrase')).ToBe(True);
  Expect<Integer>(Accepted).ToBe(0);
end;

{ Live network: a publicly trusted host is the only way to show that
  anchors-only ignores the platform store while system-plus-anchors keeps
  it. Self-skips unless LWPT_ENABLE_NETWORK=1, and when a plain request
  cannot resolve, connect or finish before its deadline. }
procedure TTransportSecurityClientOptionsE2ETests.TestLiveTrustModesDifferOnSystemStore;
var
  Error: string;
  Options: THTTPRequestOptions;

  { '' when the host answered. }
  function Request(const ATLS: TTransportSecurityClientOptions): string;
  begin
    Result := '';
    Options.TLS := ATLS;
    try
      HTTPHead(LIVE_HTTPS_URL, nil, Options);
    except
      on E: EHTTPError do Result := E.Message;
    end;
  end;

  function IsUnreachable(const AError: string): Boolean;
  begin
    Result := Contains(AError, 'resolve') or Contains(AError, 'connect')
      or Contains(AError, 'deadline');
  end;

  { The network can also fail after an earlier request succeeded. A plain
    request then tells a dead network from a trust mode that hangs. The
    mode has a second try, as the network can recover in between. }
  function Reached(const ATLS: TTransportSecurityClientOptions; out AError: string): Boolean;
  var
    Attempt: Integer;
    Plain: string;
  begin
    Result := True;
    for Attempt := 1 to 2 do
    begin
      AError := Request(ATLS);
      if not IsUnreachable(AError) then Exit;
      Plain := Request(DefaultHTTPRequestOptions.TLS);
      if IsUnreachable(Plain) then
      begin
        WriteLn('  [skip] ', LIVE_HTTPS_URL, ' unreachable: ', Plain);
        Exit(False);
      end;
    end;
  end;

begin
  if GetEnvironmentVariable('LWPT_ENABLE_NETWORK') <> '1' then
  begin
    WriteLn('  [skip] LWPT_ENABLE_NETWORK=1 not set; live trust-mode check skipped');
    Expect<Boolean>(True).ToBe(True);
    Exit;
  end;
  Options := DefaultHTTPRequestOptions;
  Options.RequestTimeoutMilliseconds := 30000;
  Options.MaximumRedirects := 0;
  if not Reached(SystemAndAnchors(UNRELATED_ROOT_PATH), Error) then
  begin
    Expect<Boolean>(True).ToBe(True);
    Exit;
  end;
  Expect<string>(Error).ToBe('');
  if Reached(AnchorsOnly(UNRELATED_ROOT_PATH), Error) then
    Expect<Boolean>(Contains(Error, 'verification')).ToBe(True)
  else Expect<Boolean>(True).ToBe(True);
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientSameOriginRedirectKeepsInsecureMode;
var
  Response: THTTPResponse;
  Server: TLoopbackTLSServer;
begin
  Server := TLoopbackTLSServer.Create(SELF_SIGNED_PKCS12_PATH, tsivPermissive,
    [RedirectResponse('/next'), OK_RESPONSE]);
  try
    Response := HTTPGet('https://localhost:' + IntToStr(Server.Port) + '/',
      nil, HTTPSOptions(InsecureOptions));
    Server.Join;
    Expect<Integer>(Response.StatusCode).ToBe(200);
    Expect<Boolean>(Response.Redirected).ToBe(True);
    Expect<string>(Server.Outcome(1).Error).ToBe('');
  finally
    Server.Free;
  end;
end;

{ Cross-origin cases assert on the target server, which never receives a
  request when the option was dropped. On OpenSSL the option-less client
  completes the handshake before judging the peer, so the target's record
  distinguishes a dropped option from a carried one. }
procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientCrossOriginRedirectDropsInsecureMode;
var
  Failed: Boolean;
  Origin, Target: TLoopbackTLSServer;
begin
  Target := TLoopbackTLSServer.Create(SELF_SIGNED_PKCS12_PATH, tsivPermissive,
    [OK_RESPONSE]);
  try
    Origin := TLoopbackTLSServer.Create(SELF_SIGNED_PKCS12_PATH,
      tsivPermissive,
      [RedirectResponse('https://localhost:' + IntToStr(Target.Port) + '/')]);
    try
      Failed := False;
      try
        HTTPGet('https://localhost:' + IntToStr(Origin.Port) + '/', nil,
          HTTPSOptions(InsecureOptions));
      except
        on EHTTPError do
          Failed := True;
      end;
      Origin.Join;
      Target.Join;
      Expect<Boolean>(Failed).ToBe(True);
      Expect<string>(Origin.Outcome(0).Error).ToBe('');
      Expect<Integer>(Target.Served).ToBe(1);
      Expect<Boolean>(Target.Outcome(0).Error <> '').ToBe(True);
    finally
      Origin.Free;
    end;
  finally
    Target.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientSameOriginRedirectKeepsClientIdentity;
var
  ClientError: string;
  Response: THTTPResponse;
  Server: TLoopbackTLSServer;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [RedirectResponse('/next'), OK_RESPONSE], True);
  try
    ClientError := '';
    try
      Response := HTTPGet('https://localhost:' + IntToStr(Server.Port) +
        '/', nil, HTTPSOptions(ClientIdentityOptions));
    except
      on E: EHTTPError do
        ClientError := E.Message;
    end;
    if ClientError <> '' then
    begin
      { The first hop failed, so the second connection never comes. }
      Server.WaitServed(1);
      Server.Terminate;
      Expect<string>(Server.Outcome(0).Error).ToBe('');
      Expect<string>(ClientError).ToBe('');
    end;
    Server.Join;
    Expect<Integer>(Response.StatusCode).ToBe(200);
    Expect<Boolean>(Response.Redirected).ToBe(True);
    Expect<Boolean>(Server.Outcome(1).HandshakeSucceeded).ToBe(True);
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientCrossOriginRedirectDropsClientIdentity;
var
  Failed: Boolean;
  Origin, Target: TLoopbackTLSServer;
begin
  Target := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE], True);
  try
    Origin := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
      [RedirectResponse('https://localhost:' + IntToStr(Target.Port) + '/')],
      True);
    try
      Failed := False;
      try
        HTTPGet('https://localhost:' + IntToStr(Origin.Port) + '/', nil,
          HTTPSOptions(ClientIdentityOptions));
      except
        on EHTTPError do
          Failed := True;
      end;
      Origin.Join;
      { The origin hop must succeed with the identity before the target's
        outcome means anything; its record carries the backend's reason. }
      Expect<string>(Origin.Outcome(0).Error).ToBe('');
      Expect<Boolean>(Origin.Outcome(0).HandshakeSucceeded).ToBe(True);
      Target.Join;
      { A carried identity would let the target's handshake succeed on
        every backend where the client finishes before judging the peer;
        without it the requiring target refuses the handshake itself. }
      Expect<Boolean>(Failed).ToBe(True);
      Expect<Integer>(Target.Served).ToBe(1);
      Expect<Boolean>(Target.Outcome(0).HandshakeSucceeded).ToBe(False);
    finally
      Origin.Free;
    end;
  finally
    Target.Free;
  end;
end;

{ The plaintext target has its own port, so this proves the credentials stay
  off a downgraded hop, not that the scheme alone decides it. }
procedure TTransportSecurityClientOptionsE2ETests.TestHTTPClientDowngradeRedirectDropsCredentials;
var
  Captured: string;
  Headers: THTTPHeaders;
  Origin: TLoopbackTLSServer;
  Target: TMockHTTPServer;
begin
  SetLength(Headers, 2);
  Headers[0].Name := 'Authorization';
  Headers[0].Value := 'Bearer secret';
  Headers[1].Name := 'Cookie';
  Headers[1].Value := 'session=secret';
  Target := TMockHTTPServer.Create(BuildSimpleResponse(nil));
  try
    Target.Start;
    Origin := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
      [RedirectResponse('http://localhost:' + IntToStr(Target.Port) + '/')]);
    try
      HTTPGet('https://localhost:' + IntToStr(Origin.Port) + '/', Headers,
        HTTPSOptions(AnchorsOnly(TEST_ROOT_PATH)));
      Origin.Join;
      Target.WaitDone;
      Expect<string>(Origin.Outcome(0).Error).ToBe('');
      SetString(Captured, PAnsiChar(@Target.ReceivedRequest[0]),
        Length(Target.ReceivedRequest));
      Expect<Boolean>(Pos('GET / HTTP/1.1', Captured) = 1).ToBe(True);
      Expect<Boolean>(Pos('secret', Captured) > 0).ToBe(False);
    finally
      Origin.Free;
    end;
  finally
    Target.Free;
  end;
end;

procedure RunFailedServerConstructionProbe;
begin
  try
    { The empty path fails while opening the identity, after the suspended
      worker was created and before it can start. }
    TLoopbackTLSServer.Create('', tsivStrict, [OK_RESPONSE]).Free;
  except
    on E: EFOpenError do
    begin
      WriteLn(ErrOutput, E.ClassName, ': ', E.Message);
      ExitCode := IDENTITY_OPEN_FAILURE_EXIT_CODE;
    end;
  end;
end;

{$IFDEF MSWINDOWS}
function TerminateChildHandle(AProcess: THandle;
  AExitCode: LongWord): LongBool; stdcall;
  external 'kernel32.dll' name 'TerminateProcess';
{$ENDIF}

function ChildExitedWithin(AChild: TProcess;
  const ATimeoutMilliseconds: QWord): Boolean;
var
  StartedAt: QWord;
begin
  StartedAt := GetTickCount64;
  while AChild.Running and
        (GetTickCount64 - StartedAt < ATimeoutMilliseconds) do
    Sleep(10);
  Result := not AChild.Running;
end;

procedure CheckClientProbe(const AArgument: string; const ATimeout, AExpected: Integer);
var
  Child: TProcess;
begin
  Child := TProcess.Create(nil);
  try
    Child.Executable := ExpandFileName(ParamStr(0));
    Child.Parameters.Add(AArgument);
    Child.Execute;
    if not ChildExitedWithin(Child, ATimeout) then
    begin
      {$IFDEF UNIX}
      FpKill(Child.ProcessID, SIGKILL);
      {$ENDIF}
      {$IFDEF MSWINDOWS}
      TerminateChildHandle(Child.ProcessHandle, 1);
      {$ENDIF}
      if not ChildExitedWithin(Child, CHILD_CLEANUP_TIMEOUT_MILLISECONDS) then
        raise Exception.Create('Failed to stop the TLS fixture probe child');
      raise Exception.CreateFmt('TLS fixture probe exceeded its %d ms deadline',
        [ATimeout]);
    end;
    Expect<Integer>(Child.ExitCode).ToBe(AExpected);
    {$IFDEF UNIX}
    if AExpected = 0 then Expect<Integer>(Child.ExitStatus).ToBe(0);
    {$ENDIF}
  finally
    Child.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.
  TestFailedServerConstructionReportsError;
begin
  CheckClientProbe(FAILED_SERVER_CONSTRUCTION_PROBE,
    FAILED_SERVER_CONSTRUCTION_TIMEOUT_MILLISECONDS, IDENTITY_OPEN_FAILURE_EXIT_CODE);
end;

{$IFDEF UNIX}
procedure RunResetClientProbe(const AWrite: Boolean);
var
  Server: TLoopbackTLSServer;
  Socket: TSocket;
  Connection: TTransportSecurityConnection;
  Request: AnsiString;
  Buffer: array[0..4095] of Byte;
  Deadline: QWord;
  Received: Integer;
  Failed: Boolean;
  Limits: THTTPRequestLimits;
  Plain: THTTPConnection;
begin
  Server := TLoopbackTLSServer.Create(SERVER_PKCS12_PATH, tsivStrict,
    [OK_RESPONSE], False, ltResetAfterRequest);
  try
    FillChar(Connection, SizeOf(Connection), 0);
    Socket := ConnectLoopback(Server.Port);
    try
      StartBoundedTransportSecurity(Connection, Socket, 'localhost',
        AnchorsOnly(TEST_ROOT_PATH), STEP_TIMEOUT_MILLISECONDS);
      try
        Request := CLIENT_REQUEST;
        if TransportSecurityWrite(Connection, @Request[1], Length(Request)) <> Length(Request) then
          raise Exception.Create('reset probe request was short');
        Server.Join;
        if Server.Outcome(0).Error <> '' then
          raise Exception.Create(Server.Outcome(0).Error);
        { Drain tickets and consume ECONNRESET. The next send must face
          EPIPE even on a kernel that delivers the reset to the first write. }
        Deadline := GetTickCount64 + STEP_TIMEOUT_MILLISECONDS;
        repeat
          Received := fpRecv(Socket, @Buffer[0], SizeOf(Buffer), MSG_DONTWAIT);
          if Received < 0 then
          begin
            if fpgeterrno = ESysECONNRESET then Break;
            if not TestSocketWouldBlock then
              raise Exception.Create('unexpected error waiting for reset');
            Sleep(1);
          end;
          if (Received = 0) or (GetTickCount64 >= Deadline) then
            raise Exception.Create('the server did not reset the socket');
        until False;
        if AWrite then
        begin
          Failed := False;
          try
            TransportSecurityWrite(Connection, @Request[1], Length(Request));
          except
            on E: ETransportSecurityError do Failed := True;
          end;
          if not Failed then raise Exception.Create('TLS write did not report reset');
        end;
      finally
        CloseTransportSecurity(Connection);
      end;
      { TLS leaves its caller's socket open. It has already received the
        reset, so the next plain HTTP send hits EPIPE without a timing race. }
      Failed := False;
      Plain := nil;
      Limits := THTTPRequestLimits.Create(
        DEFAULT_REQUEST_TIMEOUT_MILLISECONDS, nil);
      try
        Plain := THTTPConnection.Create(fpDup(Socket),
          ResolveHTTPHost('127.0.0.1')[0]);
        try
          Plain.Send(BytesOf(Request), Limits);
        except
          on E: EHTTPError do Failed := E.Message = 'Send failed';
        end;
      finally
        Plain.Free;
        Limits.Free;
      end;
      if not Failed then raise Exception.Create('HTTP write did not report reset');
    finally
      CloseTestSocket(Socket);
    end;
  finally
    Server.Free;
  end;
end;

procedure TTransportSecurityClientOptionsE2ETests.TestClientResetDoesNotSignal;
begin
  CheckClientProbe(RESET_CLIENT_PROBE, 3 * STEP_TIMEOUT_MILLISECONDS, 0);
end;
{$ENDIF}

procedure TTransportSecurityClientOptionsE2ETests.SetupTests;
begin
  Test('a silent peer cannot hold a blocking socket past the TLS deadline',
    TestSilentHandshake);
  Test('the opening budget includes a partial TLS application record',
    TestBoundedOpeningExchange);
  Test('clearing the deadline allows a split response past the handshake budget',
    TestClearedHandshakeDeadline);
  {$IFDEF UNIX}
  Test('signals preserve a blocking TLS handshake, write and split read',
    TestInterruptedBlockingSession);
  Test('signals preserve an existing whole-request TLS deadline',
    TestInterruptedRequestDeadline);
  Test('bounded client reads retry Unix signals within the remaining budget',
    TestBoundedReadRetriesSignalsWithinBudget);
  {$ENDIF}
  Test('bounded client reads drain buffered plaintext and buffered TLS records',
    TestBoundedReadDrainsBufferedPlaintextAndRecords);
  Test('bounded client reads time out on partial records, preserve state across retries, and clear deadlines',
    TestBoundedReadPartialTimeoutRetryAndClear);
  Test('bounded client reads raise ETransportSecurityError on corrupt ciphertext and restore blocking mode',
    TestBoundedReadRaisesOnCorruptCiphertext);
  Test('bounded client reads distinguish clean close_notify from unauthenticated and truncated EOF',
    TestBoundedReadDistinguishesCleanCloseFromTruncatedEof);
  Test('bounded client reads honor deadlines across continuous wire progress and recover on retry',
    TestBoundedReadBoundsContinuousWireProgressAndRecovers);
  Test('bounded client reads bound native protocol loops and poll budgets and recover on retry',
    TestBoundedReadBoundsNativeLoopsAndPollBudget);
  Test('bounded client reads reject negative timeouts, active session deadlines, and Unix nonblocking sockets',
    TestBoundedReadRejectsInvalidArgumentsAndActiveSessionDeadline);
  Test('a failed loopback server constructor reports its identity open error',
    TestFailedServerConstructionReportsError);
  {$IFDEF UNIX}
  {$IF DEFINED(LINUX) OR DEFINED(DARWIN)}
  Test('HTTP and TLS sends survive a peer reset with default SIGPIPE',
    TestClientResetDoesNotSignal);
  {$ELSE}
  Skip('HTTP and TLS sends survive a peer reset with default SIGPIPE',
    TestClientResetDoesNotSignal, 'per-send suppression covers Linux and macOS');
  {$ENDIF}
  {$ENDIF}
  Test('anchors-only trust verifies a server issued by the configured CA',
    TestAnchorsOnlyVerifiesConfiguredCA);
  Test('anchors-only trust rejects an unrelated CA as a verification failure',
    TestAnchorsOnlyRejectsUnrelatedCA);
  {$IFDEF MSWINDOWS}
  Skip('anchors-only verification never fetches unreachable certificate URLs',
    TestAnchorsOnlyNeverFetchesUnreachableURLs,
    'covered server-less by TransportSecurity.Test on Windows');
  Skip('the anchor pass makes no observable certificate retrieval',
    TestAnchorPassMakesNoObservableRetrieval,
    'covered server-less by TransportSecurity.Test on Windows');
  {$ELSE}
  Test('anchors-only verification never fetches unreachable certificate URLs',
    TestAnchorsOnlyNeverFetchesUnreachableURLs);
  Test('the anchor pass makes no observable certificate retrieval',
    TestAnchorPassMakesNoObservableRetrieval);
  {$ENDIF}
  {$IFDEF DARWIN}
  Test('the macOS anchor pass evaluates with network fetching disabled',
    TestAnchorPassEvaluatesWithNetworkFetchDisabled);
  {$ELSE}
  Skip('the macOS anchor pass evaluates with network fetching disabled',
    TestAnchorPassEvaluatesWithNetworkFetchDisabled,
    'Secure Transport only: OpenSSL never fetches, and Windows pins its ' +
    'offline anchor engine in TransportSecurity.Test');
  {$ENDIF}
  Test('system-plus-anchors trust verifies the configured CA',
    TestSystemAndAnchorsVerifiesConfiguredCA);
  Test('system-plus-anchors trust still rejects an unrelated CA',
    TestSystemAndAnchorsRejectsUnrelatedCA);
  Test('peer certificate query returns the server leaf DER',
    TestPeerCertificateIsServerLeaf);
  Test('client identity satisfies a server that requires a certificate',
    TestClientIdentitySatisfiesRequiringServer);
  Test('a server that requires a certificate refuses an anonymous client',
    TestRequiringServerRefusesAnonymousClient);
  Test('InsecureSkipVerify connects to a self-signed server',
    TestInsecureSkipVerifyAcceptsSelfSignedServer);
  Test('a self-signed server fails without InsecureSkipVerify',
    TestSelfSignedServerFailsWithoutInsecureSkipVerify);
  Test('InsecureSkipVerify tolerates a host-name mismatch',
    TestInsecureSkipVerifyAcceptsHostMismatch);
  Test('a host-name mismatch fails verification without InsecureSkipVerify',
    TestHostMismatchFailsVerification);
  Test('only DNS names use SNI and IP addresses require an IP subjectAltName',
    TestServerNameAndIPIdentity);
  Test('HTTPClient trusts a private CA through request TLS options',
    TestHTTPClientTrustsPrivateCA);
  Test('a TLS connection serves a second request and shows when it ended',
    TestConnectionServesTwoRequests);
  Test('HTTPClient raises EHTTPTLSVerificationError only for a refused peer',
    TestHTTPClientClassifiesVerificationFailures);
  Test('HTTPClient keeps TLS options across a same-origin redirect',
    TestHTTPClientSameOriginRedirectKeepsOptions);
  Test('HTTPClient drops TLS options on a cross-origin redirect',
    TestHTTPClientCrossOriginRedirectDropsOptions);
  Test('HTTPClient rejects invalid TLS options before connecting',
    TestHTTPClientRejectsInvalidOptionsBeforeConnecting);
  Test('a validating server refuses a client identity from another hierarchy',
    TestRequiringServerRefusesForeignClientIdentity);
  Test('HTTPClient rejects a natively malformed anchor before connecting',
    TestHTTPClientRejectsMalformedAnchorBeforeConnecting);
  Test('HTTPClient rejects a corrupt client identity before connecting',
    TestHTTPClientRejectsCorruptIdentityBeforeConnecting);
  Test('HTTPClient rejects a wrong identity passphrase before connecting',
    TestHTTPClientRejectsWrongPassphraseBeforeConnecting);
  Test('live: anchors-only ignores the system store, system-plus-anchors keeps it',
    TestLiveTrustModesDifferOnSystemStore);
  Test('HTTPClient keeps InsecureSkipVerify across a same-origin redirect',
    TestHTTPClientSameOriginRedirectKeepsInsecureMode);
  Test('HTTPClient drops InsecureSkipVerify on a cross-origin redirect',
    TestHTTPClientCrossOriginRedirectDropsInsecureMode);
  Test('HTTPClient keeps the client identity across a same-origin redirect',
    TestHTTPClientSameOriginRedirectKeepsClientIdentity);
  Test('HTTPClient drops the client identity on a cross-origin redirect',
    TestHTTPClientCrossOriginRedirectDropsClientIdentity);
  Test('HTTPClient drops credentials on a redirect to plaintext',
    TestHTTPClientDowngradeRedirectDropsCredentials);
end;

{$IFDEF UNIX}
var
  PreviousHandler: SignalHandler;
{$ENDIF}
{$IFDEF MSWINDOWS}
var
  WSAData: TWSAData;
{$ENDIF}
begin
  {$IFDEF UNIX}
  if (ParamCount = 1) and (ParamStr(1) = RESET_CLIENT_PROBE) then
  begin
    FpSignal(SIGPIPE, SignalHandler(SIG_DFL));
    RunResetClientProbe(True);
    RunResetClientProbe(False);
    PreviousHandler := FpSignal(SIGPIPE, SignalHandler(SIG_DFL));
    if Assigned(PreviousHandler) then
      raise Exception.Create('the HTTP or TLS client changed the SIGPIPE handler');
    Exit;
  end;
  { A peer that closes first must surface as EPIPE, not kill the runner. }
  FpSignal(SIGPIPE, SignalHandler(SIG_IGN));
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  if WinSock2.WSAStartup($0202, WSAData) <> 0 then
    raise Exception.Create('WSAStartup failed');
  {$ENDIF}
  if (ParamCount = 1) and (ParamStr(1) = FAILED_SERVER_CONSTRUCTION_PROBE) then
  begin
    RunFailedServerConstructionProbe;
    Exit;
  end;
  TestRunnerProgram.AddSuite(TTransportSecurityClientOptionsE2ETests.Create(
    'TransportSecurity: client options E2E'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

{ HTTP2Requests.E2E.Test -- requests that share their TLS connections
  (THTTPRequestOptions.Connections), against a loopback server that speaks
  HTTP/2 or refuses it. Only OpenSSL offers HTTP/2. }

program HTTP2Requests.E2E.Test;

{$I ../../source/Shared.inc}

{$IF DEFINED(UNIX) AND NOT DEFINED(DARWIN)}
uses
  cthreads,
  BaseUnix,
  Classes,
  SysUtils,

  DynLibs,
  HTTPClient,
  HTTPClient.Cancellation,
  HTTPClient.Connections,
  HTTPClient.HPACK,
  HTTPClient.Limits,
  OpenSSL,
  Sockets,
  TestingPascalLibrary;

const
  HTTP2_FRAME_HEADER_BYTES = 9;
  HTTP2_PREFACE_BYTES = 24;
  HTTP2_DATA = 0;
  HTTP2_HEADERS = 1;
  HTTP2_RESET = 3;
  HTTP2_SETTINGS = 4;
  HTTP2_GOAWAY = 7;
  HTTP2_ENDS_STREAM = $01;
  HTTP2_ACKNOWLEDGED = $01;
  HTTP2_ENDS_HEADERS = $04;
  HTTP2_REFUSED_STREAM = 7;
  HTTP2_CANCEL = 8;
  { How many requests at once a server of a few allows later. }
  MORE_STREAMS = 7;
  { a field block of one ":status: 200" }
  HPACK_STATUS_200 = $88;
  TIMEOUT_MILLISECONDS = 10000;
  FIXTURES = 'packages/httpclient/source/fixtures/';
  ROOT_CERTIFICATE_PATH = FIXTURES + 'test-root-cert.pem';
  INTERMEDIATE_CERTIFICATE_PATH =
    FIXTURES + 'localhost-test-intermediate-cert.pem';
  SERVER_CERTIFICATE_PATH = FIXTURES + 'localhost-test-leaf-cert.pem';
  SERVER_KEY_PATH = FIXTURES + 'localhost-test-leaf-key.pem';


{ The value of the first field AName, or ''. }
function Field(const AHeaders: THTTPHeaders; const AName: string): string;
var
  Header: THTTPHeader;
begin
  for Header in AHeaders do
    if SameText(Header.Name, AName) then
      Exit(Header.Value);
  Result := '';
end;

type
  { Keeps every exchange a request reports. }
  TExchangeLog = class
  public
    Exchanges: array of THTTPExchange;
    { Cancelled as the first exchange is reported, when given. }
    Cancellation: TNetworkCancellation;
    procedure Add(const AExchange: THTTPExchange);
    { A line for each: the method, the status, whether the connection was new
      or reused, and a letter for each step made, "-" for one not made. Checks
      that the steps fit in the exchange's whole time. }
    function Summary: string;
  end;

procedure TExchangeLog.Add(const AExchange: THTTPExchange);
begin
  SetLength(Exchanges, Length(Exchanges) + 1);
  Exchanges[High(Exchanges)] := AExchange;
  if Assigned(Cancellation) then
    Cancellation.Cancel;
end;

function TExchangeLog.Summary: string;
const
  STEP_LETTERS: array[THTTPExchangeStep] of Char = (
    'L', 'C', 'T', 'S', 'W', 'R');
  CONNECTION: array[Boolean] of string = (' new ', ' reused ');
var
  Exchange: THTTPExchange;
  Step: THTTPExchangeStep;
  Total: Int64;
begin
  Result := '';
  for Exchange in Exchanges do
  begin
    if Result <> '' then
      Result := Result + '|';
    Result := Result + Exchange.Method + ' ' + IntToStr(Exchange.StatusCode) +
      CONNECTION[Exchange.ReusedConnection];
    Total := 0;
    for Step := Low(THTTPExchangeStep) to High(THTTPExchangeStep) do
      if Exchange.StepNanoseconds[Step] = HTTP_STEP_NOT_MADE then
        Result := Result + '-'
      else
      begin
        Result := Result + STEP_LETTERS[Step];
        Inc(Total, Exchange.StepNanoseconds[Step]);
      end;
    if (Exchange.StartedNanoseconds = 0) or
       (Total > Exchange.FinishedNanoseconds - Exchange.StartedNanoseconds) then
      Result := Result + ' (its steps do not fit in its time)';
  end;
end;

{ OpenSSL's server side, which the client's bindings have no use for. }

type
  TProtocolChoice = function(ASession: PSSL; AChosen: PPByte;
    AChosenLength: PByte; AOffer: PByte; AOfferLength: Cardinal;
    AData: Pointer): LongInt; cdecl;

function SetEnvironmentVariable(const AName, AValue: PAnsiChar;
  const AOverwrite: Integer): Integer; cdecl; external 'c' name 'setenv';

function RequiredSymbol(const AName: string): Pointer;
begin
  Result := GetProcedureAddress(SSLLibHandle, AName);
  if not Assigned(Result) then
    raise Exception.Create('OpenSSL has no ' + AName);
end;

procedure SetProtocolChoice(const AContext: PSSL_CTX;
  const AChoice: TProtocolChoice; const AData: Pointer);
var
  SetChoice: procedure(AContext: PSSL_CTX; AChoice: TProtocolChoice;
    AData: Pointer); cdecl;
begin
  @SetChoice := RequiredSymbol('SSL_CTX_set_alpn_select_cb');
  SetChoice(AContext, AChoice, AData);
end;

{ A context with the test certificate, for a server thread, or nil with
  AFailure set. The client loads OpenSSL before it sends its hello, which
  waits in the socket until then. }
function CreateServerContext(var AFailure: string): PSSL_CTX;
const
  LOAD_WAIT_MILLISECONDS = 10000;
var
  Deadline: QWord;
  ServerMethod: function: PSSL_METHOD; cdecl;
  UseFile: function(AContext: PSSL_CTX; AFile: PAnsiChar;
    AType: LongInt): LongInt; cdecl;
begin
  Deadline := GetTickCount64 + LOAD_WAIT_MILLISECONDS;
  while not IsSSLloaded and (GetTickCount64 < Deadline) do
    Sleep(5);
  if not IsSSLloaded then
  begin
    AFailure := 'the client never loaded OpenSSL';
    Exit(nil);
  end;
  @ServerMethod := RequiredSymbol('TLS_server_method');
  Result := SslCtxNew(ServerMethod());
  @UseFile := RequiredSymbol('SSL_CTX_use_certificate_file');
  if UseFile(Result, SERVER_CERTIFICATE_PATH, SSL_FILETYPE_PEM) <> 1 then
    AFailure := 'the server could not load its certificate';
  @UseFile := RequiredSymbol('SSL_CTX_use_PrivateKey_file');
  if UseFile(Result, SERVER_KEY_PATH, SSL_FILETYPE_PEM) <> 1 then
    AFailure := 'the server could not load its key';
  { It sends the chain it finds here. }
  if SslCtxLoadVerifyLocations(Result, INTERMEDIATE_CERTIFICATE_PATH,
     '') <> 1 then
    AFailure := 'the server could not load its intermediate certificate';
end;

{ A listener on a free loopback port. }
function CreateLoopbackListener(out APort: Word): cint;
const
  BACKLOG = 16;
var
  Address: TInetSockAddr;
  Size: TSockLen;
begin
  Address := Default(TInetSockAddr);
  Address.sin_family := AF_INET;
  Address.sin_addr := StrToNetAddr('127.0.0.1');
  Size := SizeOf(Address);
  Result := fpSocket(AF_INET, SOCK_STREAM, 0);
  if (Result < 0) or (fpBind(Result, @Address, Size) <> 0) or
     (fpListen(Result, BACKLOG) <> 0) or
     (fpGetSockName(Result, @Address, @Size) <> 0) then
    raise Exception.Create('no loopback listener');
  APort := ntohs(Address.sin_port);
end;

{ The next connection, or -1 when AIsStopping or none came for a while. Its
  receives and sends have a limit too, so the server's thread always ends. }
function AcceptWithin(const AListener: cint;
  const AIsStopping: PBoolean): cint;
const
  POLL_MILLISECONDS = 10;
var
  Descriptor: TPollFd;
  Limit: TTimeVal;
  Waited: Integer;
begin
  Descriptor.fd := AListener;
  Descriptor.events := POLLIN;
  Descriptor.revents := 0;
  Waited := 0;
  while fpPoll(@Descriptor, 1, POLL_MILLISECONDS) <= 0 do
  begin
    Inc(Waited, POLL_MILLISECONDS);
    if (Waited >= TIMEOUT_MILLISECONDS) or AIsStopping^ then
      Exit(-1);
  end;
  Result := fpAccept(AListener, nil, nil);
  if Result < 0 then
    Exit;
  Limit.tv_sec := TIMEOUT_MILLISECONDS div 1000;
  Limit.tv_usec := 0;
  fpSetSockOpt(Result, SOL_SOCKET, SO_RCVTIMEO, @Limit, SizeOf(Limit));
  fpSetSockOpt(Result, SOL_SOCKET, SO_SNDTIMEO, @Limit, SizeOf(Limit));
end;

type
  { An HTTP/2 server over TLS that serves one connection after another until
    Stop. What it does with a request depends on the path: "/together" is
    answered once TogetherCount of them are open, the last one first; "/echo"
    with its body; "/moved" with a redirect to "/ok"; "/refused" is refused,
    "/excluded" is left out by a server that goes away and "/lost" loses the
    connection, the first time each; "/refusing" and "/losing" do so every
    time; "/steps" does what the next letter of Steps says, "r" for the one and
    "l" for the other; "/half" is refused after its status; "/more" is
    answered by a server that allows more requests from now on, and "/away" by
    one that goes away; "/late" is answered when the client resets
    another request; "/silent" is not answered; anything else is answered with
    "ok". }
  THTTP2TestServer = class(TThread)
  private
    FListener: cint;
    FStreamsMaximum: Integer;
    FIsStopping: Boolean;
    FJoined: Boolean;
    FSession: PSSL;
    FTogether: array of Integer;
    FHasRefused, FHasExcluded, FHasLost: Boolean;
    { The client of the connection offered HTTP/2. }
    FIsOffered: Boolean;
    FLateStream: Integer;
    FEchoStream: Integer;
    FEchoBody: TBytes;
    function ReadBytes(const ALength: Integer; out ABytes: TBytes): Boolean;
    procedure WriteFrame(const AKind, AFlags: Byte;
      const AIdentifier: Integer; const APayload: TBytes);
    procedure Answer(const AIdentifier: Integer; const ABody: TBytes;
      const AStatus: string = '200'; const ALocation: string = '');
    { False when the connection is to be closed. }
    function ServeRequest(const AIdentifier: Integer;
      const AHeaders: THTTPHeaders): Boolean;
    procedure AllowStreams(const ACount: Integer);
    procedure ServeFrames;
    procedure ServeHTTP1;
  protected
    procedure Execute; override;
  public
    Port: Word;
    TogetherCount: Integer;
    { It chooses no protocol, and answers this many HTTP/1.1 requests on each
      connection. }
    RefusesHTTP2: Boolean;
    AnswerCount: Integer;
    Steps: string;
    StepCount: Integer;
    { The requests that arrived so far. }
    RequestCount: Integer;
    { What happened, once the server has stopped: the connections made, those
      that offered HTTP/2, the requests as "<method> <path>;" and the error codes of the client's
      resets. }
    Connections: Integer;
    OfferCount: Integer;
    Requests: string;
    Resets: string;
    Failure: string;
    { AStreamsMaximum: the requests at once it allows, 0 for no limit. }
    constructor Create(const AStreamsMaximum: Integer = 0);
    destructor Destroy; override;
    procedure Stop;
  end;

const
  CHOSEN_PROTOCOL: array[0..1] of AnsiChar = 'h2';

{ RFC 7301: the server chooses from the client's offer. }
function ChooseHTTP2(ASession: PSSL; AChosen: PPByte; AChosenLength: PByte;
  AOffer: PByte; AOfferLength: cuint; AData: Pointer): cint; cdecl;
const
  EXPECTED_OFFER: RawByteString = #2'h2'#8'http/1.1';
  PROTOCOL_CHOSEN = 0;
  NO_PROTOCOL = 3;
var
  Offer: RawByteString;
begin
  SetString(Offer, PAnsiChar(AOffer), AOfferLength);
  if Offer <> EXPECTED_OFFER then
    Exit(NO_PROTOCOL);
  Inc(THTTP2TestServer(AData).OfferCount);
  if THTTP2TestServer(AData).RefusesHTTP2 then
    Exit(NO_PROTOCOL);
  THTTP2TestServer(AData).FIsOffered := True;
  AChosen^ := @CHOSEN_PROTOCOL[0];
  AChosenLength^ := Length(CHOSEN_PROTOCOL);
  Result := PROTOCOL_CHOSEN;
end;

function BigEndianBytes(const AValue: Cardinal): TBytes;
begin
  Result := TBytes.Create(Byte(AValue shr 24), Byte(AValue shr 16),
    Byte(AValue shr 8), Byte(AValue));
end;

function BigEndianValue(const ABytes: TBytes; const AOffset: Integer): Cardinal;
begin
  Result := Cardinal(ABytes[AOffset]) shl 24 or
    Cardinal(ABytes[AOffset + 1]) shl 16 or
    Cardinal(ABytes[AOffset + 2]) shl 8 or ABytes[AOffset + 3];
end;

constructor THTTP2TestServer.Create(const AStreamsMaximum: Integer);
begin
  FListener := -1;
  FStreamsMaximum := AStreamsMaximum;
  FListener := CreateLoopbackListener(Port);
  inherited Create(False);
end;

destructor THTTP2TestServer.Destroy;
begin
  if FListener >= 0 then
    CloseSocket(FListener);
  inherited Destroy;
end;

{ The client has closed its connections. }
procedure THTTP2TestServer.Stop;
begin
  FIsStopping := True;
  { A thread can be joined only once. }
  if FJoined then Exit;
  WaitFor;
  FJoined := True;
end;

function THTTP2TestServer.ReadBytes(const ALength: Integer;
  out ABytes: TBytes): Boolean;
var
  Count, Offset: Integer;
begin
  ABytes := nil;
  SetLength(ABytes, ALength);
  Offset := 0;
  while Offset < ALength do
  begin
    Count := SslRead(FSession, @ABytes[Offset], ALength - Offset);
    if Count <= 0 then
      Exit(False);
    Inc(Offset, Count);
  end;
  Result := True;
end;

procedure THTTP2TestServer.WriteFrame(const AKind, AFlags: Byte;
  const AIdentifier: Integer; const APayload: TBytes);
var
  Bytes: TBytes;
begin
  Bytes := Concat(TBytes.Create(Byte(Length(APayload) shr 16),
    Byte(Length(APayload) shr 8), Byte(Length(APayload)), AKind, AFlags),
    BigEndianBytes(AIdentifier), APayload);
  SslWrite(FSession, @Bytes[0], Length(Bytes));
end;

procedure THTTP2TestServer.Answer(const AIdentifier: Integer;
  const ABody: TBytes; const AStatus, ALocation: string);
var
  Headers: THTTPHeaders;
begin
  Headers := nil;
  SetLength(Headers, 1);
  Headers[0].Name := ':status';
  Headers[0].Value := AStatus;
  if ALocation <> '' then
  begin
    SetLength(Headers, 2);
    Headers[1].Name := 'location';
    Headers[1].Value := ALocation;
  end;
  WriteFrame(HTTP2_HEADERS, HTTP2_ENDS_HEADERS, AIdentifier,
    EncodeHPACK(Headers));
  WriteFrame(HTTP2_DATA, HTTP2_ENDS_STREAM, AIdentifier, ABody);
end;

function THTTP2TestServer.ServeRequest(const AIdentifier: Integer;
  const AHeaders: THTTPHeaders): Boolean;
var
  Index: Integer;
  OK: TBytes;
  Path: string;
  Step: Char;
begin
  Result := True;
  Step := #0;
  OK := TEncoding.UTF8.GetBytes('ok');
  Path := Field(AHeaders, ':path');
  Requests := Requests + Field(AHeaders, ':method') + ' ' + Path +
    ';';
  InterlockedIncrement(RequestCount);
  if (Path = '/steps') and (StepCount < Length(Steps)) then
  begin
    Inc(StepCount);
    Step := Steps[StepCount];
  end;
  if Path = '/more' then
    AllowStreams(MORE_STREAMS);
  { Before the answer: the client's next request could overtake it. }
  if Path = '/away' then
    WriteFrame(HTTP2_GOAWAY, 0, 0, Concat(BigEndianBytes(AIdentifier),
      BigEndianBytes(0)));
  if Path = '/together' then
  begin
    SetLength(FTogether, Length(FTogether) + 1);
    FTogether[High(FTogether)] := AIdentifier;
    if Length(FTogether) = TogetherCount then
      for Index := High(FTogether) downto 0 do
        Answer(FTogether[Index], OK);
  end
  else if Path = '/echo' then
  begin
    FEchoStream := AIdentifier;
    FEchoBody := nil;
  end
  else if Path = '/moved' then
    Answer(AIdentifier, nil, '302', '/ok')
  else if Path = '/half' then
  begin
    WriteFrame(HTTP2_HEADERS, HTTP2_ENDS_HEADERS, AIdentifier,
      TBytes.Create(HPACK_STATUS_200));
    WriteFrame(HTTP2_RESET, 0, AIdentifier,
      BigEndianBytes(HTTP2_REFUSED_STREAM));
  end
  else if (Path = '/refusing') or (Step = 'r') or
    ((Path = '/refused') and not FHasRefused) then
  begin
    FHasRefused := True;
    WriteFrame(HTTP2_RESET, 0, AIdentifier,
      BigEndianBytes(HTTP2_REFUSED_STREAM));
  end
  else if (Path = '/excluded') and not FHasExcluded then
  begin
    FHasExcluded := True;
    WriteFrame(HTTP2_GOAWAY, 0, 0, Concat(BigEndianBytes(AIdentifier - 2),
      BigEndianBytes(0)));
  end
  else if (Path = '/losing') or (Step = 'l') or
    ((Path = '/lost') and not FHasLost) then
  begin
    FHasLost := True;
    Result := False;
  end
  else if Path = '/late' then
    FLateStream := AIdentifier
  else if Path <> '/silent' then
    Answer(AIdentifier, OK);
end;

procedure THTTP2TestServer.AllowStreams(const ACount: Integer);
const
  MAX_CONCURRENT_STREAMS = 3;
begin
  WriteFrame(HTTP2_SETTINGS, 0, 0, Concat(
    TBytes.Create(0, MAX_CONCURRENT_STREAMS), BigEndianBytes(ACount)));
end;

procedure THTTP2TestServer.ServeFrames;
const
  HEADERS_MAXIMUM = 65536;
var
  Decoder: THPACKDecoder;
  Head, Payload: TBytes;
  Headers: THTTPHeaders;
  Identifier: Integer;
begin
  Decoder := THPACKDecoder.Create;
  try
    if not ReadBytes(HTTP2_PREFACE_BYTES, Payload) then
      Exit;
    if FStreamsMaximum = 0 then
      WriteFrame(HTTP2_SETTINGS, 0, 0, nil)
    else
      AllowStreams(FStreamsMaximum);
    while ReadBytes(HTTP2_FRAME_HEADER_BYTES, Head) and
      ReadBytes(BigEndianValue(Head, 0) shr 8, Payload) do
    begin
      Identifier := Integer(BigEndianValue(Head, 5));
      case Head[3] of
        HTTP2_SETTINGS:
          if Head[4] and HTTP2_ACKNOWLEDGED = 0 then
            WriteFrame(HTTP2_SETTINGS, HTTP2_ACKNOWLEDGED, 0, nil);
        HTTP2_HEADERS:
          if not Decoder.Decode(Payload, HEADERS_MAXIMUM, Headers) or
            not ServeRequest(Identifier, Headers) then
            Exit;
        HTTP2_DATA:
          if Identifier = FEchoStream then
          begin
            FEchoBody := Concat(FEchoBody, Payload);
            if Head[4] and HTTP2_ENDS_STREAM <> 0 then
              Answer(Identifier, FEchoBody);
          end;
        HTTP2_RESET:
          begin
            Resets := Resets + IntToStr(BigEndianValue(Payload, 0)) + ';';
            if FLateStream <> 0 then
              Answer(FLateStream, TEncoding.UTF8.GetBytes('ok'));
            FLateStream := 0;
          end;
      end;
    end;
  finally
    Decoder.Free;
  end;
end;

{ A request without a body arrives in one read. }
procedure THTTP2TestServer.ServeHTTP1;
const
  ANSWER: AnsiString =
    'HTTP/1.1 200 OK'#13#10'Content-Length: 2'#13#10#13#10'ok';
var
  Buffer: array[0..4095] of Byte;
  I: Integer;
begin
  for I := 1 to AnswerCount do
    if SslRead(FSession, @Buffer[0], SizeOf(Buffer)) > 0 then
      SslWrite(FSession, @ANSWER[1], Length(ANSWER));
end;

procedure THTTP2TestServer.Execute;
var
  Connection: cint;
  Context: PSSL_CTX;
begin
  Context := nil;
  try
    while not FIsStopping do
    begin
      Connection := AcceptWithin(FListener, @FIsStopping);
      if Connection < 0 then
        Continue;
      FSession := nil;
      try
        if not Assigned(Context) then
        begin
          Context := CreateServerContext(Failure);
          if not Assigned(Context) then
            Exit;
          SetProtocolChoice(Context, @ChooseHTTP2, Self);
        end;
        FSession := SslNew(Context);
        SslSetFd(FSession, Connection);
        FIsOffered := False;
        if SslAccept(FSession) = 1 then
        begin
          Inc(Connections);
          if FIsOffered then
            ServeFrames
          else if RefusesHTTP2 then
            ServeHTTP1;
        end
        else
          Failure := 'the TLS handshake failed';
      finally
        if Assigned(FSession) then
          SslFree(FSession);
        CloseSocket(Connection);
      end;
    end;
  finally
    if Assigned(Context) then
      SslCtxFree(Context);
  end;
end;

type
  { Runs one request, or asks a pool for a connection, on a thread. }
  TConcurrentRequest = class(TThread)
  protected
    procedure Execute; override;
  public
    URL: string;
    Options: THTTPRequestOptions;
    TimeoutMilliseconds: Integer;
    Outcome: string;
    constructor Create(const AURL: string; const AOptions: THTTPRequestOptions;
      const ATimeoutMilliseconds: Integer = TIMEOUT_MILLISECONDS);
  end;

{ The status and the body of a response, or the error. }
function RequestOutcome(const AMethod, AURL: string; const ABody: TBytes;
  const AOptions: THTTPRequestOptions;
  const ATimeoutMilliseconds: Integer = TIMEOUT_MILLISECONDS): string;
var
  Options: THTTPRequestOptions;
  Response: THTTPResponse;
begin
  try
    Options := AOptions;
    Options.RequestTimeoutMilliseconds := ATimeoutMilliseconds;
    Response := HTTPRequest(AMethod, AURL, ABody, nil, Options);
    Result := IntToStr(Response.StatusCode) + ' ' +
      string(TEncoding.UTF8.GetString(Response.Body));
  except
    on E: Exception do
      if IsLimitError(E) then
        Result := 'error: ' + E.ClassName
      else
        Result := 'error: ' + E.Message;
  end;
end;

constructor TConcurrentRequest.Create(const AURL: string;
  const AOptions: THTTPRequestOptions; const ATimeoutMilliseconds: Integer);
begin
  URL := AURL;
  Options := AOptions;
  TimeoutMilliseconds := ATimeoutMilliseconds;
  inherited Create(False);
end;

procedure TConcurrentRequest.Execute;
begin
  Outcome := RequestOutcome('GET', URL, nil, Options, TimeoutMilliseconds);
end;

{ The outcomes of ACount requests to AURL made at the same time. }
function OutcomesAtOnce(const ACount: Integer; const AURL: string;
  const AOptions: THTTPRequestOptions): string;
var
  Index: Integer;
  Threads: array of TConcurrentRequest;
begin
  Result := '';
  Threads := nil;
  SetLength(Threads, ACount);
  for Index := 0 to High(Threads) do
    Threads[Index] := TConcurrentRequest.Create(AURL, AOptions);
  for Index := 0 to High(Threads) do
  begin
    Threads[Index].WaitFor;
    Result := Result + Threads[Index].Outcome + ';';
    Threads[Index].Free;
  end;
end;

type
  { What each HTTP/2 test needs: a server, and a policy whose requests share
    their connections and are logged. }
  THTTP2Fixture = class
  public
    Log: TExchangeLog;
    Options: THTTPRequestOptions;
    Server: THTTP2TestServer;
    constructor Create(const AStreamsMaximum: Integer = 0);
    destructor Destroy; override;
    function URL(const APath: string): string;
    function Fetch(const APath: string; const AMethod: string = 'GET';
      const ABody: TBytes = nil): string;
    { Closes the connections and the server; what the server saw:
      "<connections> <requests>". }
    function Finish: string;
  end;

constructor THTTP2Fixture.Create(const AStreamsMaximum: Integer);
begin
  inherited Create;
  Log := TExchangeLog.Create;
  Options := DefaultHTTPRequestOptions;
  Options.OnExchange := Log.Add;
  Options.Connections := THTTPConnectionPool.Create;
  Server := THTTP2TestServer.Create(AStreamsMaximum);
end;

destructor THTTP2Fixture.Destroy;
begin
  if Assigned(Server) then
    Finish;
  Server.Free;
  Options.Connections.Free;
  Log.Free;
  inherited;
end;

function THTTP2Fixture.URL(const APath: string): string;
begin
  Result := Format('https://localhost:%d%s', [Server.Port, APath]);
end;

function THTTP2Fixture.Fetch(const APath, AMethod: string;
  const ABody: TBytes): string;
begin
  Result := RequestOutcome(AMethod, URL(APath), ABody, Options);
end;

function THTTP2Fixture.Finish: string;
begin
  Options.Connections.Close;
  Server.Stop;
  Result := IntToStr(Server.Connections) + ' ' + Server.Requests +
    Server.Failure;
end;

type
  { Asked as a request's host check, and refuses the address check it is told
    to. }
  THopGate = class
  public
    AddressChecks, DenyAddressCheck: Integer;
    function Check(const AHost: string; const APort: Integer;
      const AResolvedAddress: string; out AReason: string): Boolean;
  end;

function THopGate.Check(const AHost: string; const APort: Integer;
  const AResolvedAddress: string; out AReason: string): Boolean;
begin
  AReason := 'denied by the test';
  if AResolvedAddress <> '' then
    Inc(AddressChecks);
  Result := (AResolvedAddress = '') or (AddressChecks <> DenyAddressCheck);
end;

type
  THTTP2RequestTests = class(TTestSuite)
  protected
    procedure BeforeAll; override;
  public
    procedure SetupTests; override;
    procedure TestRequestsShareAnHTTP2Connection;
    procedure TestRequestsAtOnceShareAnHTTP2Connection;
    procedure TestRequestsAtOnceWithoutHTTP2;
    procedure TestRequestsShareATLSConnection;
    procedure TestHTTP2RequestTheServerRefused;
    procedure TestLostHTTP2Connection;
    procedure TestHTTP2ServerThatGoesAway;
    procedure TestHTTP2ReaderEndsEarly;
    procedure TestHTTP2RequestThatEndsEarly;
    procedure TestSharedHTTP2ConnectionIsChecked;
    procedure TestHTTP2StreamLimit;
    procedure TestHTTP2RequestRefusedAfterItsAnswerBegan;
    procedure TestHTTP2RequestLostAndRefused;
    procedure TestHTTP2IsForSharedConnections;
  end;

{ The client trusts the test root, and the server may write to a connection
  the client has closed. }
procedure THTTP2RequestTests.BeforeAll;
begin
  fpSignal(SIGPIPE, signalhandler(SIG_IGN));
  if SetEnvironmentVariable('SSL_CERT_FILE',
     PAnsiChar(AnsiString(ExpandFileName(ROOT_CERTIFICATE_PATH))), 1) <> 0 then
    raise Exception.Create('setenv(SSL_CERT_FILE) failed');
end;

procedure THTTP2RequestTests.TestRequestsShareAnHTTP2Connection;
var
  Body: TBytes;
  Exchange: THTTPExchange;
  Fixture: THTTP2Fixture;
begin
  Body := TEncoding.UTF8.GetBytes('sent');
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/moved')).ToBe('200 ok');
    { A method that changes something is sent on it too. }
    Expect<string>(Fixture.Fetch('/echo', 'POST', Body)).ToBe('200 sent');
    Expect<string>(Fixture.Finish)
      .ToBe('1 GET /moved;GET /ok;POST /echo;');
    Expect<string>(Fixture.Log.Summary).ToBe('GET 302 new LCTSWR|' +
      'GET 200 reused ---SWR|POST 200 reused ---SWR');

    Exchange := Fixture.Log.Exchanges[2];
    Expect<string>(Exchange.ResponseProtocol).ToBe('HTTP/2');
    Expect<string>(Exchange.StatusText).ToBe('');
    Expect<Integer>(Exchange.RequestBodyBytes).ToBe(Length(Body));
    Expect<Integer>(Exchange.ResponseBodyBytes).ToBe(Length(Body));
    Expect<string>(Field(Exchange.RequestHeaders, ':authority'))
      .ToBe(Format('localhost:%d', [Fixture.Server.Port]));
    Expect<string>(Field(Exchange.RequestHeaders, 'content-length'))
      .ToBe('4');
    Expect<string>(Field(Exchange.RequestHeaders, 'host')).ToBe('');
    Expect<string>(Field(Exchange.RequestHeaders, 'connection')).ToBe('');
  finally
    Fixture.Free;
  end;
end;

procedure THTTP2RequestTests.TestRequestsAtOnceShareAnHTTP2Connection;
const
  COUNT = 8;
var
  Expected: string;
  Fixture: THTTP2Fixture;
  Index: Integer;
begin
  Expected := '';
  for Index := 1 to COUNT do
    Expected := Expected + '200 ok;';
  Fixture := THTTP2Fixture.Create;
  try
    Fixture.Options.OnExchange := nil;
    { The server answers none of them before it has them all. }
    Fixture.Server.TogetherCount := COUNT;
    Expect<string>(OutcomesAtOnce(COUNT, Fixture.URL('/together'),
      Fixture.Options)).ToBe(Expected);
    Fixture.Finish;
    Expect<Integer>(Fixture.Server.Connections).ToBe(1);
  finally
    Fixture.Free;
  end;
end;

{ Requests that shared a connection would fail, and so would one that waited
  for another's to be shared. }
procedure THTTP2RequestTests.TestRequestsAtOnceWithoutHTTP2;
var
  Fixture: THTTP2Fixture;
begin
  Fixture := THTTP2Fixture.Create;
  try
    Fixture.Options.OnExchange := nil;
    Fixture.Server.RefusesHTTP2 := True;
    Fixture.Server.AnswerCount := 1;
    Expect<string>(OutcomesAtOnce(3, Fixture.URL('/'), Fixture.Options))
      .ToBe('200 ok;200 ok;200 ok;');
    Expect<string>(Fixture.Finish).ToBe('3 ');
    Expect<Integer>(Fixture.Server.OfferCount).ToBe(3);
  finally
    Fixture.Free;
  end;
end;

procedure THTTP2RequestTests.TestRequestsShareATLSConnection;
var
  Fixture: THTTP2Fixture;
begin
  Fixture := THTTP2Fixture.Create;
  try
    Fixture.Server.RefusesHTTP2 := True;
    Fixture.Server.AnswerCount := 2;
    Expect<string>(Fixture.Fetch('/')).ToBe('200 ok');
    Expect<string>(Fixture.Fetch('/')).ToBe('200 ok');
    Expect<string>(Fixture.Fetch('/')).ToBe('200 ok');
    Expect<string>(Fixture.Log.Summary).ToBe('GET 200 new LCTSWR|' +
      'GET 200 reused ---SWR|GET 200 new LCTSWR');
    Expect<string>(Fixture.Finish).ToBe('2 ');
  finally
    Fixture.Free;
  end;
end;

procedure THTTP2RequestTests.TestHTTP2RequestTheServerRefused;
var
  Fixture: THTTP2Fixture;
begin
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/refused', 'POST',
      TEncoding.UTF8.GetBytes('sent'))).ToBe('200 ok');
    Expect<string>(Fixture.Finish).ToBe('1 POST /refused;POST /refused;');
    { One hop, on the connection its first attempt opened. }
    Expect<string>(Fixture.Log.Summary).ToBe('POST 200 reused ---SWR');
  finally
    Fixture.Free;
  end;

  { It asks a server that refuses every time six times in all. }
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/refusing'))
      .ToBe('error: HTTP/2 stream reset by the server: REFUSED_STREAM');
    Expect<string>(Fixture.Finish).ToBe('1 GET /refusing;GET /refusing;' +
      'GET /refusing;GET /refusing;GET /refusing;GET /refusing;');
  finally
    Fixture.Free;
  end;
end;

procedure THTTP2RequestTests.TestLostHTTP2Connection;
var
  Fixture: THTTP2Fixture;
begin
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Expect<string>(Fixture.Fetch('/lost')).ToBe('200 ok');
    Expect<string>(Fixture.Finish).ToBe('2 GET /ok;GET /lost;GET /lost;');
  finally
    Fixture.Free;
  end;

  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Expect<string>(Copy(Fixture.Fetch('/lost', 'POST'), 1, 6))
      .ToBe('error:');
    Expect<string>(Fixture.Finish).ToBe('1 GET /ok;POST /lost;');
  finally
    Fixture.Free;
  end;

  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Expect<string>(Fixture.Fetch('/lost', 'OPTIONS')).ToBe('200 ok');
    Expect<string>(Fixture.Finish)
      .ToBe('2 GET /ok;OPTIONS /lost;OPTIONS /lost;');
  finally
    Fixture.Free;
  end;

  { Not on a connection that never answered, and only once. }
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Copy(Fixture.Fetch('/lost'), 1, 6)).ToBe('error:');
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Expect<string>(Copy(Fixture.Fetch('/losing'), 1, 6)).ToBe('error:');
    Expect<string>(Fixture.Finish)
      .ToBe('3 GET /lost;GET /ok;GET /losing;GET /losing;');
  finally
    Fixture.Free;
  end;
end;

procedure THTTP2RequestTests.TestHTTP2ServerThatGoesAway;
var
  Fixture: THTTP2Fixture;
begin
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/away')).ToBe('200 ok');
    Expect<string>(Fixture.Fetch('/ok', 'POST')).ToBe('200 ok');
    Expect<string>(Fixture.Finish).ToBe('2 GET /away;POST /ok;');
  finally
    Fixture.Free;
  end;

  { A request it did nothing with, as it went away. }
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Expect<string>(Fixture.Fetch('/excluded', 'POST')).ToBe('200 ok');
    Expect<string>(Fixture.Finish)
      .ToBe('2 GET /ok;POST /excluded;POST /excluded;');
  finally
    Fixture.Free;
  end;
end;

{ The request that times out reads for both until then, and the server answers
  the other one only once it has told it so. }
procedure THTTP2RequestTests.TestHTTP2ReaderEndsEarly;
const
  SHORT_TIMEOUT_MILLISECONDS = 300;
var
  Fixture: THTTP2Fixture;
  Reader: TConcurrentRequest;
begin
  Fixture := THTTP2Fixture.Create;
  Reader := nil;
  try
    Fixture.Options.OnExchange := nil;
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Reader := TConcurrentRequest.Create(Fixture.URL('/silent'),
      Fixture.Options, SHORT_TIMEOUT_MILLISECONDS);
    while not Reader.Finished and
      (Fixture.Server.RequestCount < 2) do
      Sleep(1);
    Expect<string>(Fixture.Fetch('/late')).ToBe('200 ok');
    Reader.WaitFor;
    Expect<string>(Reader.Outcome).ToBe('error: EHTTPRequestTimeout');
    Expect<string>(Fixture.Finish).ToBe('1 GET /ok;GET /silent;GET /late;');
  finally
    Reader.Free;
    Fixture.Free;
  end;
end;

procedure THTTP2RequestTests.TestHTTP2RequestThatEndsEarly;
const
  SHORT_TIMEOUT_MILLISECONDS = 200;
var
  Fixture: THTTP2Fixture;
  Refusing: THTTPRequestOptions;
begin
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Expect<string>(RequestOutcome('GET', Fixture.URL('/silent'), nil,
      Fixture.Options, SHORT_TIMEOUT_MILLISECONDS))
      .ToBe('error: EHTTPRequestTimeout');
    Fixture.Log.Cancellation := TNetworkCancellation.Create;
    try
      Refusing := Fixture.Options;
      Refusing.Cancellation := Fixture.Log.Cancellation;
      { The log cancels it as it reports the first hop. }
      Expect<string>(RequestOutcome('GET', Fixture.URL('/moved'), nil,
        Refusing)).ToBe('error: EHTTPRequestCancelled');
    finally
      Fixture.Log.Cancellation.Release;
      Fixture.Log.Cancellation := nil;
    end;
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Expect<string>(Fixture.Finish)
      .ToBe('1 GET /ok;GET /silent;GET /moved;GET /ok;');
    Expect<string>(Fixture.Server.Resets).ToBe(IntToStr(HTTP2_CANCEL) + ';');
  finally
    Fixture.Free;
  end;
end;

procedure THTTP2RequestTests.TestSharedHTTP2ConnectionIsChecked;
var
  Fixture: THTTP2Fixture;
  Gate: THopGate;
begin
  Fixture := THTTP2Fixture.Create;
  Gate := THopGate.Create;
  try
    Fixture.Options.HostCheck := Gate.Check;
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    { Every address is refused. }
    Fixture.Options.Destination.PrivateAddressPolicy := papDeny;
    Expect<string>(Copy(Fixture.Fetch('/ok'), 1, 6)).ToBe('error:');
    Fixture.Options.Destination.PrivateAddressPolicy := papAllow;
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    { Only the address of the open connection is refused, so the request opens
      its own, which the server is too busy with the first one to take. }
    Gate.DenyAddressCheck := Gate.AddressChecks + 1;
    Expect<string>(Copy(RequestOutcome('GET', Fixture.URL('/ok'), nil,
      Fixture.Options, 200), 1, 6)).ToBe('error:');
    Expect<string>(Fixture.Log.Summary).ToBe('GET 200 new LCTSWR|' +
      'GET 0 new L-----|GET 200 reused ---SWR|GET 0 new LCT---');
    Fixture.Finish;
    Expect<string>(Fixture.Server.Requests).ToBe('GET /ok;GET /ok;');
  finally
    Gate.Free;
    Fixture.Free;
  end;
end;

{ The server answers one request while it has another, which it does not
  answer, so a third one opens a connection, and the server is too busy to
  accept it. It says how many it allows in its first settings, and an answer
  may tell of more. }
procedure THTTP2RequestTests.TestHTTP2StreamLimit;
const
  SHORT_TIMEOUT_MILLISECONDS = 300;
var
  Fixture: THTTP2Fixture;
  Silent: TConcurrentRequest;
begin
  Fixture := THTTP2Fixture.Create(1);
  Silent := nil;
  try
    Fixture.Options.OnExchange := nil;
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Silent := TConcurrentRequest.Create(Fixture.URL('/silent'),
      Fixture.Options, SHORT_TIMEOUT_MILLISECONDS * 2);
    while not Silent.Finished and (Fixture.Server.RequestCount < 2) do
      Sleep(1);
    Expect<string>(RequestOutcome('GET', Fixture.URL('/ok'), nil,
      Fixture.Options, SHORT_TIMEOUT_MILLISECONDS))
      .ToBe('error: EHTTPRequestTimeout');
    Silent.WaitFor;
    Expect<string>(Fixture.Fetch('/more')).ToBe('200 ok');
    { MORE_STREAMS now. }
    Fixture.Server.TogetherCount := 3;
    Expect<string>(OutcomesAtOnce(3, Fixture.URL('/together'),
      Fixture.Options)).ToBe('200 ok;200 ok;200 ok;');
    Fixture.Finish;
    Expect<string>(Fixture.Server.Requests).ToBe('GET /ok;GET /silent;' +
      'GET /more;GET /together;GET /together;GET /together;');
  finally
    Silent.Free;
    Fixture.Free;
  end;
end;

procedure THTTP2RequestTests.TestHTTP2RequestRefusedAfterItsAnswerBegan;
var
  Fixture: THTTP2Fixture;
begin
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Fixture.Fetch('/half', 'POST'))
      .ToBe('error: HTTP/2 stream reset by the server: REFUSED_STREAM');
    Expect<string>(Fixture.Finish).ToBe('1 POST /half;');
  finally
    Fixture.Free;
  end;
end;

type
  { Sends another request on the fixture's connection once the server has done
    AStepCount steps, as the address of that connection is checked for the
    next one. }
  TRequestBetweenSteps = class
  public
    Fixture: THTTP2Fixture;
    StepCount: Integer;
    Outcome: string;
    function Check(const AHost: string; const APort: Integer;
      const AResolvedAddress: string; out AReason: string): Boolean;
  end;

function TRequestBetweenSteps.Check(const AHost: string; const APort: Integer;
  const AResolvedAddress: string; out AReason: string): Boolean;
var
  Options: THTTPRequestOptions;
begin
  AReason := '';
  Result := True;
  if (AResolvedAddress = '') or (Outcome <> '') or
     (Fixture.Server.StepCount <> StepCount) then
    Exit;
  Options := Fixture.Options;
  Options.HostCheck := nil;
  Outcome := RequestOutcome('GET', Fixture.URL('/ok'), nil, Options);
end;

procedure THTTP2RequestTests.TestHTTP2RequestLostAndRefused;
var
  Between: TRequestBetweenSteps;
  Fixture: THTTP2Fixture;
begin
  { A refusal does not use up the one time a lost request is sent again. }
  Fixture := THTTP2Fixture.Create;
  try
    Fixture.Server.Steps := 'rl';
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Expect<string>(Fixture.Fetch('/steps')).ToBe('200 ok');
    Expect<string>(Fixture.Finish)
      .ToBe('2 GET /ok;GET /steps;GET /steps;GET /steps;');
  finally
    Fixture.Free;
  end;

  { It is one time, also when the second connection had answered as well. }
  Fixture := THTTP2Fixture.Create;
  Between := TRequestBetweenSteps.Create;
  try
    Fixture.Server.Steps := 'lrl';
    Between.Fixture := Fixture;
    Between.StepCount := 2;
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Fixture.Options.HostCheck := Between.Check;
    Expect<string>(Copy(Fixture.Fetch('/steps'), 1, 6)).ToBe('error:');
    Expect<string>(Between.Outcome).ToBe('200 ok');
    Expect<string>(Fixture.Finish).ToBe(
      '2 GET /ok;GET /steps;GET /steps;GET /ok;GET /steps;');
  finally
    Between.Free;
    Fixture.Free;
  end;
end;

{ The server closes a connection that did not offer HTTP/2. }
procedure THTTP2RequestTests.TestHTTP2IsForSharedConnections;
var
  Fixture: THTTP2Fixture;
begin
  Fixture := THTTP2Fixture.Create;
  try
    Expect<string>(Copy(RequestOutcome('GET', Fixture.URL('/ok'), nil,
      DefaultHTTPRequestOptions), 1, 6)).ToBe('error:');
    Expect<string>(Fixture.Fetch('/ok')).ToBe('200 ok');
    Expect<string>(Fixture.Finish).ToBe('2 GET /ok;');
    Expect<Integer>(Fixture.Server.OfferCount).ToBe(1);
  finally
    Fixture.Free;
  end;
end;

procedure THTTP2RequestTests.SetupTests;
begin
  Test('Requests share an HTTP/2 connection',
    TestRequestsShareAnHTTP2Connection);
  Test('Requests made at once share the first one''s HTTP/2 connection',
    TestRequestsAtOnceShareAnHTTP2Connection);
  Test('Requests made at once to a server without HTTP/2 use a connection each',
    TestRequestsAtOnceWithoutHTTP2);
  Test('Requests share an idle TLS connection',
    TestRequestsShareATLSConnection);
  Test('A request an HTTP/2 server refused is sent again',
    TestHTTP2RequestTheServerRefused);
  Test('Only GET, HEAD and OPTIONS are sent again when an HTTP/2 connection is lost',
    TestLostHTTP2Connection);
  Test('An HTTP/2 connection the server ends takes no more requests',
    TestHTTP2ServerThatGoesAway);
  Test('A request that reads for another one may end first',
    TestHTTP2ReaderEndsEarly);
  Test('A request that ends early leaves its HTTP/2 connection to others',
    TestHTTP2RequestThatEndsEarly);
  Test('A request on a shared HTTP/2 connection has its address checked',
    TestSharedHTTP2ConnectionIsChecked);
  Test('An HTTP/2 connection takes as many requests as the server allows',
    TestHTTP2StreamLimit);
  Test('An HTTP/2 request refused after its answer began is not sent again',
    TestHTTP2RequestRefusedAfterItsAnswerBegan);
  Test('An HTTP/2 request can be lost once and refused as well',
    TestHTTP2RequestLostAndRefused);
  Test('Only requests that share connections offer HTTP/2',
    TestHTTP2IsForSharedConnections);
end;

begin
  TestRunnerProgram.AddSuite(THTTP2RequestTests.Create(
    'HTTPClient: requests over HTTP/2'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.
{$ELSE}
uses
  SysUtils,

  TestingPascalLibrary.Protocol;

begin
  if CurrentTestInventoryMode <> '' then
    WriteLn(TEST_INVENTORY_PREFIX, '0', #9, '0');
  if CurrentTestInventoryMode <> TEST_INVENTORY_MODE_ONLY then
    WriteLn('HTTP/2 requests E2E skipped: only OpenSSL offers HTTP/2');
  ExitCode := 0;
end.
{$ENDIF}

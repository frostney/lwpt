{ HTTPClient.Connections.Test — requests that share their HTTP/1.1
  connections, against scripted loopback servers, and which connections a pool
  keeps. The HTTP2 E2E test covers requests that share an HTTP/2 one. }

program HTTPClient.Connections.Test;

{$I Shared.inc}

uses
  {$IFDEF UNIX}
  cthreads,
  Sockets,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  WinSock2,
  {$ENDIF}
  Classes,
  SysUtils,

  TestingPascalLibrary,

  HTTPClient,
  HTTPClient.Connection,
  HTTPClient.Connections,
  HTTPClient.HTTP2Connection,
  HTTPClient.Limits,
  Tests.HTTPScriptedServer;

const
  TIMEOUT_MILLISECONDS = 5000;
  SHORT_TIMEOUT_MILLISECONDS = 200;
  ORIGIN = 'http://example.test:80 65536';

type
  THTTPConnectionTests = class(TTestSuite)
  private
    FServer: TScriptedHTTPServer;
    FPool: THTTPConnectionPool;
    FOptions: THTTPRequestOptions;
    { The questions CheckHost was asked, and which one it refuses. }
    FChecked: string;
    FRefusedAt: Integer;
    FCheckCount: Integer;
    { Which of a test's TWatchedConnections are closed. }
    FIsClosed: array[0..IDLE_CONNECTIONS_MAXIMUM] of Boolean;
    { The hops made so far, one line each. }
    FHops: string;
    procedure AddExchange(const AExchange: THTTPExchange);
    function CheckHost(const AHost: string; const APort: Integer;
      const AResolvedAddress: string; out AReason: string): Boolean;
    { The status and body of a request, or its error. }
    function Fetch(const AMethod: string = 'GET';
      const APath: string = '/x'): string;
  protected
    procedure BeforeEach; override;
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
    procedure TestRequestsShareAConnection;
    procedure TestHopsShareAConnection;
    procedure TestWithoutAPool;
    procedure TestResponsesThatEndTheirConnection;
    procedure TestPostOpensItsOwn;
    procedure TestClosedWhileIdle;
    procedure TestLostRequest;
    procedure TestLostTwice;
    procedure TestTimeoutIsNotRepeated;
    procedure TestStrayBytes;
    procedure TestOtherOrigin;
    procedure TestOtherOriginGetsNoCredentials;
    procedure TestOtherHeaderLimit;
    procedure TestHopsWithTheirOwnConnection;
    procedure TestChecks;
    procedure TestOwnTimeout;
    procedure TestIdleLimits;
    procedure TestIdleHTTP2Limit;
    procedure TestAnyRequestClosesExpired;
    procedure TestClose;
    procedure TestWaitingForAnOpener;
  end;

  { A connection without a peer that says when it is closed. }
  TWatchedConnection = class(THTTPConnection)
  private
    FIsClosed: PBoolean;
  public
    constructor Create(var AIsClosed: Boolean);
    destructor Destroy; override;
  end;

  { Asks APool for a connection to share. }
  TSharingThread = class(TThread)
  private
    FPool: THTTPConnectionPool;
    FTimeoutMilliseconds: QWord;
  protected
    procedure Execute; override;
  public
    IsOpener: Boolean;
    constructor Create(const APool: THTTPConnectionPool;
      const ATimeoutMilliseconds: QWord);
  end;

function Answer(const ABody: string): AnsiString;
begin
  Result := ResponseText('200 OK', '', ABody);
end;

{ TWatchedConnection }

{ A UDP socket stays quiet on every platform. }
constructor TWatchedConnection.Create(var AIsClosed: Boolean);
begin
  AIsClosed := False;
  FIsClosed := @AIsClosed;
  {$IFDEF UNIX}
  inherited Create(fpSocket(AF_INET, SOCK_DGRAM, 0),
    ResolveHTTPHost('127.0.0.1')[0]);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  inherited Create(WinSock2.socket(AF_INET, SOCK_DGRAM, 0),
    ResolveHTTPHost('127.0.0.1')[0]);
  {$ENDIF}
end;

destructor TWatchedConnection.Destroy;
begin
  FIsClosed^ := True;
  inherited;
end;

{ TSharingThread }

constructor TSharingThread.Create(const APool: THTTPConnectionPool;
  const ATimeoutMilliseconds: QWord);
begin
  FPool := APool;
  FTimeoutMilliseconds := ATimeoutMilliseconds;
  inherited Create(False);
end;

procedure TSharingThread.Execute;
var
  Limits: THTTPRequestLimits;
begin
  Limits := THTTPRequestLimits.Create(FTimeoutMilliseconds, nil);
  try
    FPool.Share(ORIGIN, Limits, IsOpener);
  finally
    Limits.Free;
  end;
end;

{ THTTPConnectionTests }

procedure THTTPConnectionTests.BeforeEach;
begin
  FServer := TScriptedHTTPServer.Create;
  FPool := THTTPConnectionPool.Create;
  FOptions := DefaultHTTPRequestOptions;
  FOptions.RequestTimeoutMilliseconds := TIMEOUT_MILLISECONDS;
  FOptions.Connections := FPool;
  FOptions.OnExchange := AddExchange;
  FChecked := '';
  FRefusedAt := 0;
  FCheckCount := 0;
  FHops := '';
end;

procedure THTTPConnectionTests.AfterEach;
begin
  FreeAndNil(FPool);
  FreeAndNil(FServer);
end;

procedure THTTPConnectionTests.AddExchange(const AExchange: THTTPExchange);
const
  STEP_LETTERS: array[THTTPExchangeStep] of Char = (
    'L', 'C', 'T', 'S', 'W', 'R');
var
  Step: THTTPExchangeStep;
begin
  FHops := FHops + AExchange.Method + ' ' + IntToStr(AExchange.StatusCode) +
    ' ';
  if AExchange.ReusedConnection then
    FHops := FHops + 'reused ';
  for Step in THTTPExchangeStep do
    if AExchange.StepNanoseconds[Step] <> HTTP_STEP_NOT_MADE then
      FHops := FHops + STEP_LETTERS[Step];
  FHops := FHops + ';';
end;

function THTTPConnectionTests.CheckHost(const AHost: string;
  const APort: Integer; const AResolvedAddress: string;
  out AReason: string): Boolean;
begin
  Inc(FCheckCount);
  FChecked := FChecked + AHost + '=' + AResolvedAddress + ';';
  AReason := 'not today';
  Result := FCheckCount <> FRefusedAt;
end;

function THTTPConnectionTests.Fetch(const AMethod, APath: string): string;
var
  Response: THTTPResponse;
begin
  try
    Response := HTTPRequest(AMethod, FServer.URL(APath), nil, nil, FOptions);
    Result := IntToStr(Response.StatusCode) + ' ' +
      TEncoding.UTF8.GetString(Response.Body);
  except
    on E: EHTTPError do
      Result := E.ClassName + ': ' + E.Message;
  end;
end;

procedure THTTPConnectionTests.TestRequestsShareAConnection;
begin
  FServer.AddConnection([Answer('one'), 'HTTP/1.1 200 OK' + LINE_END +
    'Transfer-Encoding: chunked' + LINE_END + LINE_END + '3' + LINE_END +
    'two' + LINE_END + '0' + LINE_END + LINE_END, 'HTTP/1.1 200 OK' +
    LINE_END + 'Content-Length: 9' + LINE_END + LINE_END,
    'HTTP/1.1 204 No Content' + LINE_END + LINE_END, Answer('last')]);
  FServer.Start;
  Expect<string>(Fetch).ToBe('200 one');
  Expect<string>(Fetch).ToBe('200 two');
  Expect<string>(Fetch('HEAD')).ToBe('200 ');
  Expect<string>(Fetch('OPTIONS')).ToBe('204 ');
  Expect<string>(Fetch).ToBe('200 last');
  Expect<Integer>(FServer.AcceptedCount).ToBe(1);
  Expect<string>(FHops).ToBe('GET 200 LCSWR;GET 200 reused SWR;' +
    'HEAD 200 reused SWR;OPTIONS 204 reused SWR;GET 200 reused SWR;');
  { A server closes the connection when it is asked to. }
  Expect<Integer>(Pos('Connection:', FServer.Requests[0])).ToBe(0);
end;

procedure THTTPConnectionTests.TestHopsShareAConnection;
begin
  FServer.AddConnection([ResponseText('303 See Other',
    'Location: /next' + LINE_END, ''), Answer('next'), Answer('later')]);
  FServer.Start;
  { The connection a POST opened serves a GET too. }
  Expect<string>(Fetch('POST')).ToBe('200 next');
  Expect<string>(Fetch).ToBe('200 later');
  Expect<string>(FHops).ToBe(
    'POST 303 LCSWR;GET 200 reused SWR;GET 200 reused SWR;');
end;

procedure THTTPConnectionTests.TestWithoutAPool;
begin
  FServer.AddConnection([Answer('one')]);
  FServer.AddConnection([Answer('two')]);
  FServer.Start;
  FOptions.Connections := nil;
  Expect<string>(Fetch).ToBe('200 one');
  Expect<string>(Fetch).ToBe('200 two');
  Expect<Boolean>(Pos(LINE_END + 'Connection: close' + LINE_END,
    FServer.Requests[0]) > 0).ToBe(True);
  Expect<string>(FHops).ToBe('GET 200 LCSWR;GET 200 LCSWR;');
end;

{ The server would take another request on each connection, and none
  comes. }
procedure THTTPConnectionTests.TestResponsesThatEndTheirConnection;
const
  FIELDS: array[0..3] of string = (
    'HTTP/1.1 200 OK' + LINE_END + 'Connection: close' + LINE_END +
    'Content-Length: 0' + LINE_END,
    'HTTP/1.0 200 OK' + LINE_END + 'Content-Length: 0' + LINE_END,
    'HTTP/1.1 200 OK' + LINE_END + 'Content-Length: 0' + LINE_END +
    'Transfer-Encoding: chunked' + LINE_END,
    'HTTP/1.1 200 OK' + LINE_END + 'Connection: x, Close' + LINE_END +
    'Content-Length: 0' + LINE_END);
var
  I: Integer;
  Response: AnsiString;
begin
  for I := 0 to High(FIELDS) do
  begin
    Response := FIELDS[I] + LINE_END;
    if Pos('chunked', FIELDS[I]) > 0 then
      Response := Response + '0' + LINE_END + LINE_END;
    FServer.AddConnection([Response, Answer('again')]);
  end;
  FServer.Start;
  for I := 0 to High(FIELDS) do
    Expect<string>(Fetch).ToBe('200 ');
  Expect<Integer>(FServer.AcceptedCount).ToBe(Length(FIELDS));
end;

{ The server still waits on the first connection, so the request that opens
  another one gets no answer. }
procedure THTTPConnectionTests.TestPostOpensItsOwn;
begin
  FServer.AddConnection([Answer('one'), Answer('two')]);
  FServer.Start;
  Fetch;
  FOptions.RequestTimeoutMilliseconds := SHORT_TIMEOUT_MILLISECONDS;
  Expect<string>(Copy(Fetch('POST'), 1, 20)).ToBe('EHTTPRequestTimeout:');
  Expect<string>(FHops).ToBe('GET 200 LCSWR;POST 0 LCSW;');
end;

procedure THTTPConnectionTests.TestClosedWhileIdle;
begin
  FServer.AddConnection([Answer('one')]);
  FServer.AddConnection([Answer('two')]);
  FServer.Start;
  Expect<string>(Fetch).ToBe('200 one');
  Expect<string>(Fetch).ToBe('200 two');
  { Whether the pool saw it close or the request did, the hop is one. }
  Expect<string>(FHops).ToBe('GET 200 LCSWR;GET 200 LCSWR;');
end;

procedure THTTPConnectionTests.TestLostRequest;
begin
  { The second request is read and not answered, and the fourth is told that
    the server had given the connection up. }
  FServer.AddConnection([Answer('one'), '']);
  FServer.AddConnection([Answer('two'), ResponseText('408 Request Timeout',
    'Connection: close' + LINE_END, '')]);
  FServer.AddConnection([Answer('three')]);
  FServer.Start;
  Expect<string>(Fetch).ToBe('200 one');
  Expect<string>(Fetch).ToBe('200 two');
  Expect<string>(Fetch).ToBe('200 three');
  Expect<Integer>(FServer.RequestCount).ToBe(5);
  Expect<string>(FHops).ToBe('GET 200 LCSWR;GET 200 LCSWR;GET 200 LCSWR;');
end;

procedure THTTPConnectionTests.TestLostTwice;
begin
  FServer.AddConnection([Answer('one'), '']);
  FServer.AddConnection(['']);
  FServer.AddConnection([Answer('two')]);
  FServer.Start;
  Expect<string>(Fetch).ToBe('200 one');
  Expect<string>(Copy(Fetch, 1, 11)).ToBe('EHTTPError:');
  Expect<Integer>(FServer.RequestCount).ToBe(3);
end;

procedure THTTPConnectionTests.TestTimeoutIsNotRepeated;
begin
  { The second request is read and neither answered nor refused. }
  FServer.AddConnection([Answer('one'), '', Answer('two')]);
  FServer.Start;
  Expect<string>(Fetch).ToBe('200 one');
  FOptions.RequestTimeoutMilliseconds := SHORT_TIMEOUT_MILLISECONDS;
  Expect<string>(Copy(Fetch, 1, 20)).ToBe('EHTTPRequestTimeout:');
  FServer.Stop;
  Expect<Integer>(FServer.RequestCount).ToBe(2);
end;

procedure THTTPConnectionTests.TestStrayBytes;
begin
  { A second response, which no request asked for, never answers one. }
  FServer.AddConnection([Answer('one') + Answer('stray'), Answer('never')]);
  FServer.AddConnection([Answer('two')]);
  FServer.Start;
  Expect<string>(Fetch).ToBe('200 one');
  Expect<string>(Fetch).ToBe('200 two');
end;

procedure THTTPConnectionTests.TestOtherOrigin;
var
  First, Other: TScriptedHTTPServer;
begin
  Other := TScriptedHTTPServer.Create;
  First := FServer;
  try
    First.AddConnection([Answer('one'), Answer('two')]);
    First.Start;
    Other.AddConnection([Answer('other')]);
    Other.Start;
    Expect<string>(Fetch).ToBe('200 one');
    FServer := Other;
    Expect<string>(Fetch).ToBe('200 other');
    FServer := First;
    Expect<string>(Fetch).ToBe('200 two');
    Expect<string>(FHops).ToBe(
      'GET 200 LCSWR;GET 200 LCSWR;GET 200 reused SWR;');
  finally
    FServer := First;
    FPool.Close;
    Other.Free;
  end;
end;

procedure THTTPConnectionTests.TestOtherOriginGetsNoCredentials;
const
  SECRET = 'Bearer secret';
var
  Headers: THTTPHeaders;
  Other: TScriptedHTTPServer;
  Response: THTTPResponse;
begin
  Other := TScriptedHTTPServer.Create;
  try
    FServer.AddConnection([ResponseText('302 Found', 'Location: ' +
      Other.URL('/other') + LINE_END, ''), Answer('back')]);
    FServer.Start;
    Other.AddConnection([ResponseText('302 Found', 'Location: ' +
      FServer.URL('/back') + LINE_END, '')]);
    Other.Start;
    SetLength(Headers, 2);
    Headers[0].Name := 'Authorization';
    Headers[0].Value := SECRET;
    Headers[1].Name := 'X-Trace';
    Headers[1].Value := 'kept';
    Response := HTTPGet(FServer.URL('/x'), Headers, FOptions);
    Expect<string>(TEncoding.UTF8.GetString(Response.Body)).ToBe('back');
    { The last hop took the connection that had carried the credential. }
    Expect<string>(FHops).ToBe(
      'GET 302 LCSWR;GET 302 LCSWR;GET 200 reused SWR;');
    Expect<Boolean>(Pos(SECRET, FServer.Requests[0]) > 0).ToBe(True);
    Expect<Integer>(Pos(SECRET, Other.Requests[0])).ToBe(0);
    Expect<Boolean>(Pos('X-Trace: kept', Other.Requests[0]) > 0).ToBe(True);
    Expect<Integer>(Pos(SECRET, FServer.Requests[1])).ToBe(0);
  finally
    FPool.Close;
    Other.Free;
  end;
end;

procedure THTTPConnectionTests.TestOtherHeaderLimit;
begin
  FServer.AddConnection([Answer('one')]);
  FServer.AddConnection([Answer('two')]);
  FServer.Start;
  Fetch;
  FOptions.MaxResponseHeaderBytes := 1024;
  Expect<string>(Fetch).ToBe('200 two');
  Expect<string>(FHops).ToBe('GET 200 LCSWR;GET 200 LCSWR;');
end;

procedure THTTPConnectionTests.TestHopsWithTheirOwnConnection;
begin
  FServer.AddConnection([Answer('one'), Answer('never')]);
  FServer.Start;
  Fetch;
  { An address to dial says where to go, so an idle connection does not
    do. }
  FOptions.ConnectAddress := '127.0.0.1';
  FOptions.RequestTimeoutMilliseconds := SHORT_TIMEOUT_MILLISECONDS;
  Fetch;
  Expect<string>(FHops).ToBe('GET 200 LCSWR;GET 0 LCSW;');
end;

procedure THTTPConnectionTests.TestChecks;
begin
  FServer.AddConnection([Answer('one'), Answer('two')]);
  FServer.Start;
  Fetch;
  FOptions.HostCheck := CheckHost;
  Expect<string>(Fetch).ToBe('200 two');
  Expect<string>(FChecked).ToBe('127.0.0.1=;127.0.0.1=127.0.0.1;');
  { A refused name asks for no address. }
  FRefusedAt := 3;
  Expect<string>(Copy(Fetch, 1, 23)).ToBe('EHTTPDestinationDenied:');
  Expect<Integer>(FCheckCount).ToBe(3);
end;

procedure THTTPConnectionTests.TestOwnTimeout;
begin
  { The first request's time is over before the second one starts. }
  FServer.AddConnection([Answer('one'), Answer('two')]);
  FServer.Start;
  FOptions.RequestTimeoutMilliseconds := SHORT_TIMEOUT_MILLISECONDS;
  Expect<string>(Fetch).ToBe('200 one');
  Sleep(SHORT_TIMEOUT_MILLISECONDS + 50);
  FOptions.RequestTimeoutMilliseconds := HTTP_NO_TIMEOUT;
  Expect<string>(Fetch).ToBe('200 two');
  Expect<string>(FHops).ToBe('GET 200 LCSWR;GET 200 reused SWR;');
end;

procedure THTTPConnectionTests.TestIdleLimits;
var
  Connections: array[0..IDLE_CONNECTIONS_MAXIMUM] of THTTPConnection;
  I: Integer;
begin
  for I := 0 to High(Connections) do
  begin
    Connections[I] := TWatchedConnection.Create(FIsClosed[I]);
    FPool.Give(IntToStr(I), Connections[I]);
  end;
  { One too many: the one idle the longest is closed. }
  Expect<Boolean>(FIsClosed[0]).ToBe(True);
  Expect<Boolean>(FIsClosed[1]).ToBe(False);
  Expect<Boolean>(Assigned(FPool.Take('0'))).ToBe(False);
  Expect<Boolean>(FPool.Take('3') = Connections[3]).ToBe(True);
  Expect<Boolean>(Assigned(FPool.Take('3'))).ToBe(False);

  FPool.AgeIdleConnections(IDLE_CONNECTION_LIMIT_SECONDS - 5);
  Expect<Boolean>(FPool.Take('4') = Connections[4]).ToBe(True);
  FPool.Give('4', Connections[4]);
  { Those that were idle too long are closed whatever is asked for. }
  FPool.AgeIdleConnections(6);
  Expect<Boolean>(Assigned(FPool.Take('none'))).ToBe(False);
  Expect<Boolean>(FIsClosed[1] and FIsClosed[2]).ToBe(True);
  Expect<Boolean>(FIsClosed[4]).ToBe(False);
  Connections[3].Free;
end;

procedure THTTPConnectionTests.TestIdleHTTP2Limit;
var
  Connections: array[0..IDLE_CONNECTIONS_MAXIMUM] of THTTP2Connection;
  I: Integer;
begin
  for I := 0 to High(Connections) do
  begin
    Connections[I] := THTTP2Connection.Create(
      TWatchedConnection.Create(FIsClosed[I]),
      DEFAULT_MAX_RESPONSE_HEADER_BYTES);
    FPool.Offer(IntToStr(I), Connections[I]);
  end;
  { As many as are used at once stay open. }
  for I := 0 to High(Connections) - 1 do
    FPool.EndUse(Connections[I]);
  Expect<Boolean>(FIsClosed[0]).ToBe(False);
  FPool.EndUse(Connections[High(Connections)]);
  Expect<Boolean>(FIsClosed[0]).ToBe(True);
  Expect<Boolean>(FIsClosed[1]).ToBe(False);
  Expect<Boolean>(FIsClosed[High(Connections)]).ToBe(False);
end;

{ A POST over http takes neither kind of idle connection. }
procedure THTTPConnectionTests.TestAnyRequestClosesExpired;
var
  Shared: THTTP2Connection;
begin
  FPool.Give(ORIGIN, TWatchedConnection.Create(FIsClosed[0]));
  Shared := THTTP2Connection.Create(TWatchedConnection.Create(FIsClosed[1]),
    DEFAULT_MAX_RESPONSE_HEADER_BYTES);
  FPool.Offer(ORIGIN, Shared);
  FPool.EndUse(Shared);
  FPool.AgeIdleConnections(IDLE_CONNECTION_LIMIT_SECONDS - 5);
  FServer.AddConnection([Answer('one')]);
  FServer.AddConnection([Answer('two')]);
  FServer.Start;
  Expect<string>(Fetch('POST')).ToBe('200 one');
  Expect<Boolean>(FIsClosed[0] or FIsClosed[1]).ToBe(False);
  FPool.AgeIdleConnections(6);
  Expect<string>(Fetch('POST')).ToBe('200 two');
  Expect<Boolean>(FIsClosed[0] and FIsClosed[1]).ToBe(True);
end;

procedure THTTPConnectionTests.TestClose;
var
  Idle, Used: THTTPConnection;
begin
  Idle := TWatchedConnection.Create(FIsClosed[0]);
  Used := TWatchedConnection.Create(FIsClosed[1]);
  FPool.Give(ORIGIN, Idle);
  FPool.Close;
  Expect<Boolean>(FIsClosed[0]).ToBe(True);
  { A request that still used one gives it to a pool that keeps none. }
  Expect<Boolean>(FIsClosed[1]).ToBe(False);
  FPool.Give(ORIGIN, Used);
  Expect<Boolean>(FIsClosed[1]).ToBe(True);
end;

procedure THTTPConnectionTests.TestWaitingForAnOpener;
var
  Limits: THTTPRequestLimits;

  { How a second request fares while a first one opens a connection, which
    others may share or not. }
  function Outcome(const ATimeoutMilliseconds: QWord;
    const AHasOwnConnections: Boolean): string;
  var
    IsOpener: Boolean;
    Second: TSharingThread;
    WaitCount: Integer;
  begin
    FPool.Share(ORIGIN, Limits, IsOpener);
    Result := BoolToStr(IsOpener, 'opens', 'opens its own');
    WaitCount := FPool.WaitCount;
    Second := TSharingThread.Create(FPool, ATimeoutMilliseconds);
    try
      { A busy machine can start the thread late. }
      while not Second.Finished and (FPool.WaitCount = WaitCount) do
        Sleep(1);
      if FPool.WaitCount > WaitCount then
        Result := Result + ', waits';
      if ATimeoutMilliseconds < HTTP_NO_TIMEOUT then
        while not Second.Finished do Sleep(1);
      FPool.Opened(ORIGIN, AHasOwnConnections);
      Second.WaitFor;
      if Second.IsOpener then
        Result := Result + ', opens for others';
      if Assigned(Second.FatalException) then
        Result := Result + ', fails';
    finally
      Second.Free;
    end;
  end;

begin
  Limits := THTTPRequestLimits.Create(HTTP_NO_TIMEOUT, nil);
  try
    { The first one fails. }
    Expect<string>(Outcome(HTTP_NO_TIMEOUT, False)).ToBe('opens, waits');
    { The second one's time runs out. }
    Expect<string>(Outcome(SHORT_TIMEOUT_MILLISECONDS, False))
      .ToBe('opens, waits');
    { The first one's connection is its own, and so is each later one's. }
    Expect<string>(Outcome(HTTP_NO_TIMEOUT, True)).ToBe('opens, waits');
    Expect<string>(Outcome(HTTP_NO_TIMEOUT, True)).ToBe('opens its own');
  finally
    Limits.Free;
  end;
end;

procedure THTTPConnectionTests.SetupTests;
begin
  Test('requests share a connection', TestRequestsShareAConnection);
  Test('the hops of a request share a connection', TestHopsShareAConnection);
  Test('each request opens a connection without a pool', TestWithoutAPool);
  Test('a response may end its connection',
    TestResponsesThatEndTheirConnection);
  Test('a POST opens its own connection', TestPostOpensItsOwn);
  Test('a connection closed while idle is replaced', TestClosedWhileIdle);
  Test('a request lost on an idle connection is sent once more',
    TestLostRequest);
  Test('a request lost twice fails', TestLostTwice);
  Test('a request that timed out is not sent again',
    TestTimeoutIsNotRepeated);
  Test('bytes no request asked for end the connection', TestStrayBytes);
  Test('a connection serves its own origin only', TestOtherOrigin);
  Test('a redirect to another origin takes no credentials along',
    TestOtherOriginGetsNoCredentials);
  Test('a connection serves its own header limit only', TestOtherHeaderLimit);
  Test('a hop with a connect address opens its own connection',
    TestHopsWithTheirOwnConnection);
  Test('a reused connection has its name and address checked', TestChecks);
  Test('a reused connection has the time of its request', TestOwnTimeout);
  Test('idle connections are limited in number and time', TestIdleLimits);
  Test('idle HTTP/2 connections are limited in number', TestIdleHTTP2Limit);
  Test('any request closes what was idle too long',
    TestAnyRequestClosesExpired);
  Test('a closed pool keeps nothing', TestClose);
  Test('a request waits while another opens a connection',
    TestWaitingForAnOpener);
end;

begin
  TestRunnerProgram.AddSuite(THTTPConnectionTests.Create(
    'HTTPClient connections'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

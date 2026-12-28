{ HTTPClient.Requests.Test — what a request can be asked to do beyond a plain
  fetch: methods, redirect modes, checks of its own, cancellation, exchange
  events, a URL parser of the program's, and IPv6 hosts. HTTPClient.Test
  covers bodies, limits and the destination policy. }

program HTTPClient.Requests.Test;

{$I Shared.inc}

uses
  {$IFDEF UNIX}
  cthreads,
  {$ENDIF}
  Classes,
  SysUtils,

  TestingPascalLibrary,

  HTTPClient,
  HTTPClient.Cancellation,
  HTTPClient.Clock,
  HTTPClient.Addresses,
  HTTPClient.Connection,
  HTTPClient.Limits,
  HTTPClient.NetworkAddress,
  HTTPClient.Types,
  Tests.HTTPScriptedServer;

const
  TIMEOUT_MILLISECONDS = 5000;

type
  { What a request reported, and the checks it was given. }
  TRequestObserver = class
  public
    Exchanges: array of THTTPExchange;
    { One line for each question. }
    Asked: string;
    { The answers to them: refuses this address, or this method. }
    RefusedAddress: string;
    RefusedMethod: string;
    procedure AddExchange(const AExchange: THTTPExchange);
    function CheckHost(const AHost: string; const APort: Integer;
      const AResolvedAddress: string; out AReason: string): Boolean;
    function CheckMethodHost(const AMethod, AHost: string;
      const APort: Integer; const AResolvedAddress: string;
      out AReason: string; out AMethodDenied: Boolean): Boolean;
  end;

  { Lets every character through. }
  TCarelessURLParser = class(THTTPURLParser)
  public
    class function Parse(const AURL: string): THTTPParsedURL; override;
  end;

  TCancellingThread = class(TThread)
  private
    FCancellation: TNetworkCancellation;
  protected
    procedure Execute; override;
  public
    constructor Create(const ACancellation: TNetworkCancellation);
  end;

  { Names a URL by a scheme of its own. }
  TAliasURLParser = class(THTTPURLParser)
  public
    class function Normalize(const AURL: string): string; override;
    class function Resolve(const ABaseURL,
      ALocation: string): string; override;
  end;

  THTTPRequestTests = class(TTestSuite)
  private
    FServer: TScriptedHTTPServer;
    FObserver: TRequestObserver;
    FOptions: THTTPRequestOptions;
    { The error AMethod's request to AURL fails with, or its status. }
    function Outcome(const AURL: string;
      const AMethod: string = 'GET'): string;
    procedure ServeEach(const AResponses: array of AnsiString);
  protected
    procedure BeforeEach; override;
    procedure AfterEach; override;
  public
    procedure SetupTests; override;
    procedure TestMethods;
    procedure TestContentLength;
    procedure TestSeeOther;
    procedure TestRedirectModes;
    procedure TestRedirectLimit;
    procedure TestLocationWithoutTarget;
    procedure TestInterimResponses;
    procedure TestTrailer;
    procedure TestChunkEnd;
    procedure TestHostCheck;
    procedure TestAddressCheck;
    procedure TestMethodHostCheck;
    procedure TestCancelledBefore;
    procedure TestCancelledWhileWaiting;
    procedure TestTimeout;
    procedure TestExchanges;
    procedure TestFailedExchange;
    procedure TestURLParser;
    procedure TestURLParserText;
    procedure TestSeeOtherContentType;
    procedure TestIPv6;
    procedure TestLocalhost;
    procedure TestHeldPort;
    procedure TestInvalidName;
    procedure TestSilentAddress;
    procedure TestHeaderBytes;
  end;

function Header(const AName, AValue: string): THTTPHeaders;
begin
  Result := nil;
  SetLength(Result, 1);
  Result[0].Name := AName;
  Result[0].Value := AValue;
end;

function Redirect(const AStatus, ALocation: string): AnsiString;
begin
  Result := ResponseText(AStatus + ' Moved',
    'Location: ' + ALocation + LINE_END, '');
end;

{ TRequestObserver }

procedure TRequestObserver.AddExchange(const AExchange: THTTPExchange);
begin
  SetLength(Exchanges, Length(Exchanges) + 1);
  Exchanges[High(Exchanges)] := AExchange;
end;

function TRequestObserver.CheckHost(const AHost: string;
  const APort: Integer; const AResolvedAddress: string;
  out AReason: string): Boolean;
var
  IsMethodDenied: Boolean;
begin
  Result := CheckMethodHost('', AHost, APort, AResolvedAddress, AReason,
    IsMethodDenied);
end;

function TRequestObserver.CheckMethodHost(const AMethod, AHost: string;
  const APort: Integer; const AResolvedAddress: string; out AReason: string;
  out AMethodDenied: Boolean): Boolean;
begin
  Asked := Asked + Trim(AMethod + ' ' + AHost + '=' + AResolvedAddress) + ';';
  AMethodDenied := (RefusedMethod <> '') and (AMethod = RefusedMethod);
  Result := not AMethodDenied and
    ((RefusedAddress = '') or (AResolvedAddress <> RefusedAddress));
  if not Result then
    AReason := 'not today';
end;

{ TCancellingThread }

constructor TCancellingThread.Create(
  const ACancellation: TNetworkCancellation);
begin
  FCancellation := ACancellation;
  FCancellation.AddReference;
  inherited Create(False);
end;

procedure TCancellingThread.Execute;
begin
  Sleep(100);
  FCancellation.Cancel;
  FCancellation.Release;
end;

{ TAliasURLParser }

class function TAliasURLParser.Normalize(const AURL: string): string;
begin
  Result := StringReplace(AURL, 'alias:', 'http:', []);
end;

class function TAliasURLParser.Resolve(const ABaseURL,
  ALocation: string): string;
begin
  Result := Normalize(ALocation);
end;

{ TCarelessURLParser }

class function TCarelessURLParser.Parse(const AURL: string): THTTPParsedURL;
begin
  Result := inherited Parse(StringReplace(AURL, LINE_END, '~', []));
  Result.Path := StringReplace(Result.Path, '~', LINE_END, []);
  Result.Path := StringReplace(Result.Path, '|', ' ', []);
  Result.Host := StringReplace(Result.Host, '_', ' ', []);
  Result.Host := StringReplace(Result.Host, '~', LINE_END, []);
  { The URL as it was written, and a port beyond 16 bits. }
  Result.Scheme := Copy(AURL, 1, Length(Result.Scheme));
  if Result.Path = '/far' then
    Inc(Result.Port, High(Word) + 1);
  { Last, because StringReplace may go through a code page. }
  if Copy(Result.Host, Length(Result.Host) - 1, 2) = '--' then
    Result.Host := Copy(Result.Host, 1, Length(Result.Host) - 2) + Chr($E9);
end;

{ THTTPRequestTests }

procedure THTTPRequestTests.BeforeEach;
begin
  FServer := TScriptedHTTPServer.Create;
  FObserver := TRequestObserver.Create;
  FOptions := HTTPClient.DefaultHTTPRequestOptions;
  FOptions.RequestTimeoutMilliseconds := TIMEOUT_MILLISECONDS;
end;

procedure THTTPRequestTests.AfterEach;
begin
  FreeAndNil(FServer);
  FreeAndNil(FObserver);
end;

{ One connection for each response, as the client asks to close it. }
procedure THTTPRequestTests.ServeEach(const AResponses: array of AnsiString);
var
  Response: AnsiString;
begin
  for Response in AResponses do
    FServer.AddConnection([Response]);
  FServer.Start;
end;

function THTTPRequestTests.Outcome(const AURL, AMethod: string): string;
var
  Response: THTTPResponse;
begin
  try
    Response := HTTPRequest(AMethod, AURL, nil, nil, FOptions);
    Result := IntToStr(Response.StatusCode) + ' ' + Response.FinalURL;
  except
    on E: EHTTPError do
      Result := E.ClassName + ': ' + E.Message;
  end;
end;

procedure THTTPRequestTests.TestMethods;
const
  METHODS: array[0..6] of string = ('GET', 'HEAD', 'POST', 'PUT', 'PATCH',
    'DELETE', 'OPTIONS');
var
  I: Integer;
begin
  for I := 0 to High(METHODS) do
    FServer.AddConnection([ResponseText('204 No Content', '', '')]);
  FServer.Start;
  for I := 0 to High(METHODS) do
  begin
    Outcome(FServer.URL('/x'), METHODS[I]);
    Expect<string>(Copy(FServer.Requests[I], 1, Length(METHODS[I]) + 12))
      .ToBe(METHODS[I] + ' /x HTTP/1.1');
  end;
  Expect<string>(Outcome(FServer.URL('/x'), 'get')).ToBe(
    'EHTTPError: Unsupported HTTP method: get');
  Expect<string>(Outcome(FServer.URL('/x'), 'CONNECT')).ToBe(
    'EHTTPError: Unsupported HTTP method: CONNECT');
end;

procedure THTTPRequestTests.TestContentLength;

  function LengthField(const AMethod: string; const ABody: TBytes): string;
  const
    FIELD = LINE_END + 'Content-Length: ';
  var
    Request: string;
  begin
    HTTPRequest(AMethod, FServer.URL('/x'), ABody,
      Header('Content-Length', '99'), FOptions);
    Request := FServer.Requests[FServer.RequestCount - 1];
    if Pos(FIELD, Request) = 0 then
      Exit('none');
    Delete(Request, 1, Pos(FIELD, Request) + Length(FIELD) - 1);
    Result := Copy(Request, 1, Pos(LINE_END, Request) - 1);
  end;

var
  Body: TBytes;
  I: Integer;
begin
  Body := TBytes.Create(1, 2, 3);
  for I := 1 to 8 do
    FServer.AddConnection([ResponseText('200 OK', '', '')]);
  FServer.Start;
  { The body's own length, whatever the caller's header says. }
  Expect<string>(LengthField('GET', Body)).ToBe('none');
  Expect<string>(LengthField('POST', Body)).ToBe('3');
  Expect<string>(LengthField('POST', nil)).ToBe('0');
  Expect<string>(LengthField('PUT', nil)).ToBe('0');
  Expect<string>(LengthField('PATCH', nil)).ToBe('0');
  Expect<string>(LengthField('DELETE', nil)).ToBe('none');
  Expect<string>(LengthField('DELETE', Body)).ToBe('3');
  Expect<string>(LengthField('OPTIONS', nil)).ToBe('none');
end;

procedure THTTPRequestTests.TestSeeOther;
begin
  ServeEach([Redirect('303', '/target'), ResponseText('200 OK', '', ''),
    Redirect('303', '/target'), ResponseText('200 OK', '', '')]);
  Outcome(FServer.URL('/x'), 'HEAD');
  Expect<string>(Copy(FServer.Requests[1], 1, 14)).ToBe('HEAD /target H');
  Outcome(FServer.URL('/x'), 'PATCH');
  Expect<string>(Copy(FServer.Requests[3], 1, 14)).ToBe('GET /target HT');
end;

procedure THTTPRequestTests.TestRedirectModes;
begin
  ServeEach([Redirect('302', '/target'), Redirect('302', '/target')]);
  FOptions.RedirectMode := hrmManual;
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('302 ' + FServer.URL('/x'));
  FOptions.RedirectMode := hrmError;
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('EHTTPError: redirect ' +
    'refused: the request''s redirect mode is "error"');
  Expect<Integer>(FServer.RequestCount).ToBe(2);
end;

procedure THTTPRequestTests.TestRedirectLimit;
begin
  ServeEach([Redirect('302', '/1'), Redirect('302', '/2'),
    Redirect('302', '/1'), Redirect('302', '/2')]);
  FOptions.MaximumRedirects := 1;
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('302 ' + FServer.URL('/1'));
  FOptions.RedirectLimitIsError := True;
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe(
    'EHTTPError: redirect limit exceeded: more than 1 redirects');
end;

procedure THTTPRequestTests.TestLocationWithoutTarget;
begin
  ServeEach([Redirect('302', ''),
    ResponseText('302 Found', '', ''), Redirect('300', '/target')]);
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('302 ' + FServer.URL('/x'));
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('302 ' + FServer.URL('/x'));
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('300 ' + FServer.URL('/x'));
end;

procedure THTTPRequestTests.TestInterimResponses;
const
  HINTS = 'HTTP/1.1 103 Early Hints' + LINE_END + 'Link: </a>' + LINE_END +
    LINE_END;
  UPGRADE = 'HTTP/1.1 101 Switching Protocols' + LINE_END + LINE_END;
var
  Response: THTTPResponse;
begin
  ServeEach(['HTTP/1.1 100 Continue' + LINE_END + LINE_END + HINTS +
    ResponseText('200 OK', '', 'body'), UPGRADE,
    HINTS + HINTS + HINTS + ResponseText('200 OK', '', '')]);
  Response := HTTPGet(FServer.URL('/x'), nil, FOptions);
  Expect<Integer>(Response.StatusCode).ToBe(200);
  Expect<Integer>(Length(Response.Headers)).ToBe(1);
  Expect<Integer>(Length(Response.Body)).ToBe(4);
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('EHTTPError: Invalid ' +
    'HTTP response: an upgrade no request asked for');
  { They count towards the limit of the head. }
  FOptions.MaxResponseHeaderBytes := 2 * Length(HINTS);
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('EHTTPError: HTTP response '
    + 'headers exceed configured limit of ' +
    IntToStr(FOptions.MaxResponseHeaderBytes) + ' bytes');
end;

const
  CHUNKED = 'HTTP/1.1 200 OK' + LINE_END + 'Transfer-Encoding: chunked' +
    LINE_END + LINE_END;

procedure THTTPRequestTests.TestTrailer;
var
  Response: THTTPResponse;
begin
  ServeEach([CHUNKED + '1' + LINE_END + 'a' + LINE_END + '0' + LINE_END +
    'Digest: x' + LINE_END + LINE_END,
    CHUNKED + '0' + LINE_END + 'no field' + LINE_END + LINE_END,
    CHUNKED + '0' + LINE_END + 'a: ' + StringOfChar('b', 100) + LINE_END +
    LINE_END]);
  Response := HTTPGet(FServer.URL('/x'), nil, FOptions);
  Expect<Integer>(Length(Response.Body)).ToBe(1);
  Expect<Integer>(Length(Response.Headers)).ToBe(1);
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe(
    'EHTTPError: Invalid HTTP response: malformed chunked body');
  FOptions.MaxResponseHeaderBytes := 64;
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe(
    'EHTTPError: HTTP response trailer exceeds configured limit of 64 bytes');
end;

procedure THTTPRequestTests.TestChunkEnd;
begin
  ServeEach([CHUNKED + '1' + LINE_END + 'abc' + LINE_END,
    CHUNKED + '1' + LINE_END + 'a' + LINE_END,
    CHUNKED + '0' + LINE_END]);
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe(
    'EHTTPError: Invalid HTTP response: malformed chunked body');
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe(
    'EHTTPError: Invalid HTTP response: truncated chunked body');
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe(
    'EHTTPError: Invalid HTTP response: truncated chunked body');
end;

procedure THTTPRequestTests.TestHostCheck;
begin
  ServeEach([Redirect('302', FServer.URL('/target', 'localhost'))]);
  FOptions.HostCheck := FObserver.CheckHost;
  FObserver.RefusedAddress := '127.0.0.1';
  { That leaves ::1, where the server's port refuses connections. }
  Expect<string>(Copy(Outcome(FServer.URL('/x', 'localhost')), 1, 42)).ToBe(
    'EHTTPError: Failed to connect to localhost');
  FObserver.Asked := '';
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('EHTTPDestinationDenied: ' +
    'fetch destination not allowed: 127.0.0.1:' + IntToStr(FServer.Port) +
    ' (not today)');
  { The name first, then its address. }
  Expect<string>(FObserver.Asked).ToBe('127.0.0.1=;127.0.0.1=127.0.0.1;');
  FObserver.RefusedAddress := '';
  FObserver.Asked := '';
  Outcome(FServer.URL('/x'));
  Expect<string>(FObserver.Asked).ToBe('127.0.0.1=;127.0.0.1=127.0.0.1;' +
    'localhost=;localhost=127.0.0.1;localhost=::1;');
end;

procedure THTTPRequestTests.TestAddressCheck;
begin
  { A name none of whose addresses is allowed fails with the first refusal;
    one that is allowed is enough. }
  ServeEach([ResponseText('200 OK', '', '')]);
  FOptions.HostCheck := FObserver.CheckHost;
  FObserver.RefusedAddress := '::1';
  Expect<string>(Outcome(FServer.URL('/x', 'localhost'))).ToBe('200 ' +
    FServer.URL('/x', 'localhost'));
  FOptions.Destination.PrivateAddressPolicy := papDeny;
  Expect<string>(Outcome(FServer.URL('/x', 'localhost'))).ToBe('EHTTPError: '
    + 'fetch destination not allowed: localhost resolves to loopback address '
    + '127.0.0.1');
end;

procedure THTTPRequestTests.TestMethodHostCheck;
begin
  ServeEach([ResponseText('200 OK', '', '')]);
  FOptions.MethodHostCheck := FObserver.CheckMethodHost;
  FObserver.RefusedMethod := 'POST';
  Expect<string>(Outcome(FServer.URL('/x'), 'POST')).ToBe(
    'EHTTPDestinationDenied: fetch destination not allowed: POST 127.0.0.1:' +
    IntToStr(FServer.Port) + ' (not today)');
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('200 ' + FServer.URL('/x'));
  Expect<string>(FObserver.Asked).ToBe('POST 127.0.0.1=;GET 127.0.0.1=;' +
    'GET 127.0.0.1=127.0.0.1;');
end;

procedure THTTPRequestTests.TestCancelledBefore;
begin
  FServer.Start;
  FOptions.Cancellation := TNetworkCancellation.Create;
  FOptions.Cancellation.Cancel;
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe(
    'EHTTPRequestCancelled: HTTP request cancelled');
  FOptions.Cancellation.Release;
  FServer.Stop;
  Expect<Integer>(FServer.AcceptedCount).ToBe(0);
end;

procedure THTTPRequestTests.TestCancelledWhileWaiting;
var
  Canceller: TCancellingThread;
begin
  FServer.StaysOpen := True;
  FServer.Start;
  FOptions.RequestTimeoutMilliseconds := HTTPClient.HTTP_NO_TIMEOUT;
  FOptions.Cancellation := TNetworkCancellation.Create;
  Canceller := TCancellingThread.Create(FOptions.Cancellation);
  try
    Expect<string>(Outcome(FServer.URL('/x'))).ToBe(
      'EHTTPRequestCancelled: HTTP request cancelled');
  finally
    Canceller.Free;
    FOptions.Cancellation.Release;
  end;
end;

procedure THTTPRequestTests.TestTimeout;
begin
  FServer.StaysOpen := True;
  FServer.Start;
  FOptions.RequestTimeoutMilliseconds := 50;
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('EHTTPRequestTimeout: ' +
    'HTTP request deadline exceeded after 50 ms');
end;

procedure THTTPRequestTests.TestExchanges;
var
  Exchange: THTTPExchange;
  Response: THTTPResponse;
begin
  ServeEach([Redirect('302', '/target'),
    ResponseText('200 OK', 'X-Answer: yes' + LINE_END, 'body')]);
  FOptions.OnExchange := FObserver.AddExchange;
  Response := HTTPRequest('PUT', FServer.URL('/x'), TBytes.Create(1, 2),
    Header('X-Question', 'why'), FOptions);
  Expect<Integer>(Length(FObserver.Exchanges)).ToBe(2);

  Exchange := FObserver.Exchanges[0];
  Expect<string>(Exchange.Method + ' ' + Exchange.URL).ToBe('PUT ' +
    FServer.URL('/x'));
  Expect<Integer>(Exchange.StatusCode).ToBe(302);
  Expect<string>(Exchange.StatusText).ToBe('Moved');
  Expect<string>(Exchange.ResponseProtocol).ToBe('HTTP/1.1');
  Expect<string>(Exchange.RemoteAddress).ToBe('127.0.0.1');
  Expect<Integer>(Exchange.RequestBodyBytes).ToBe(2);
  Expect<Integer>(Exchange.RequestHeaderBytes + 2).ToBe(
    Length(FServer.Requests[0]));
  Expect<string>(Exchange.RequestHeaders[0].Name).ToBe('Host');
  Expect<string>(Exchange.RequestHeaders[High(Exchange.RequestHeaders)].Value)
    .ToBe('why');

  Exchange := FObserver.Exchanges[1];
  Expect<string>(Exchange.URL).ToBe(Response.FinalURL);
  Expect<Integer>(Exchange.ResponseBodyBytes).ToBe(4);
  Expect<Integer>(Exchange.ResponseHeaderBytes).ToBe(Length(
    ResponseText('200 OK', 'X-Answer: yes' + LINE_END, 'body')) - 4);
  Expect<string>(Exchange.ResponseHeaders[0].Name).ToBe('x-answer');
  Expect<string>(Exchange.Error).ToBe('');
  Expect<Boolean>(Exchange.StepNanoseconds[hesLookup] >= 0).ToBe(True);
  Expect<Boolean>(Exchange.StepNanoseconds[hesWait] > 0).ToBe(True);
  Expect<Boolean>(Exchange.StepNanoseconds[hesSecure] = HTTP_STEP_NOT_MADE)
    .ToBe(True);
  Expect<Boolean>(Exchange.StartedNanoseconds >=
    FObserver.Exchanges[0].FinishedNanoseconds).ToBe(True);
  Expect<Boolean>(Abs(EpochNanoseconds - Exchange.StartedEpochNanoseconds) <
    Int64(60) * 1000000000).ToBe(True);
end;

procedure THTTPRequestTests.TestFailedExchange;
begin
  ServeEach(['HTTP/1.1 200 OK' + LINE_END + 'Content-Length: 4' + LINE_END +
    LINE_END + 'ab']);
  FOptions.OnExchange := FObserver.AddExchange;
  Outcome(FServer.URL('/x'));
  FOptions.HostCheck := FObserver.CheckHost;
  FObserver.RefusedAddress := '127.0.0.1';
  Outcome(FServer.URL('/x'));
  Expect<Integer>(Length(FObserver.Exchanges)).ToBe(2);
  Expect<string>(FObserver.Exchanges[0].Error).ToBe(
    'Invalid HTTP response: truncated fixed-length body');
  Expect<Integer>(FObserver.Exchanges[0].StatusCode).ToBe(200);
  Expect<Boolean>(FObserver.Exchanges[0].StepNanoseconds[hesReceive] > 0)
    .ToBe(True);
  Expect<string>(FObserver.Exchanges[1].DeniedScope).ToBe('127.0.0.1:' +
    IntToStr(FServer.Port));
  Expect<Integer>(FObserver.Exchanges[1].StatusCode).ToBe(0);
  Expect<Boolean>(FObserver.Exchanges[1].StepNanoseconds[hesConnect] =
    HTTP_STEP_NOT_MADE).ToBe(True);
end;

procedure THTTPRequestTests.TestURLParser;
var
  Target: string;
begin
  Target := StringReplace(FServer.URL('/target'), 'http:', 'alias:', []);
  ServeEach([Redirect('302', Target), ResponseText('200 OK', '', '')]);
  FOptions.URLParser := TAliasURLParser;
  Expect<string>(Outcome(StringReplace(FServer.URL('/x'), 'http:', 'alias:',
    []))).ToBe('200 ' + FServer.URL('/target'));
end;

procedure THTTPRequestTests.TestURLParserText;
const
  REFUSAL = 'EHTTPError: HTTP request URL contains a control character';
begin
  FServer.Start;
  FOptions.URLParser := TCarelessURLParser;
  Expect<string>(Outcome(FServer.URL('/x' + LINE_END + 'X-A: b')))
    .ToBe(REFUSAL);
  Expect<string>(Outcome('http://h' + LINE_END + 'X-A/')).ToBe(REFUSAL);
  Expect<string>(Outcome(FServer.URL('/x|HTTP/1.0')))
    .ToBe('EHTTPError: HTTP request URL contains a space');
  Expect<string>(Outcome('http://h_x/'))
    .ToBe('EHTTPError: HTTP request URL contains a space');
  Expect<string>(Outcome('http://h--/'))
    .ToBe('EHTTPError: HTTP request URL has a host that is not in ASCII');
  Expect<string>(Outcome('HTTPS://h/'))
    .ToBe('EHTTPError: HTTP request URL has an unsupported scheme');
  Expect<string>(Outcome(FServer.URL('/far')))
    .ToBe('EHTTPError: HTTP request URL has an invalid port');
  { The program's own check is asked before. }
  FOptions.MethodHostCheck := FObserver.CheckMethodHost;
  FObserver.RefusedMethod := 'GET';
  Expect<Integer>(Pos('EHTTPDestinationDenied: ', Outcome('http://h--/')))
    .ToBe(1);
  Expect<Integer>(FServer.RequestCount).ToBe(0);
end;

procedure THTTPRequestTests.TestSeeOtherContentType;
begin
  ServeEach([Redirect('303', '/target'), ResponseText('200 OK', '', ''),
    Redirect('303', '/target'), ResponseText('200 OK', '', '')]);
  HTTPRequest('PATCH', FServer.URL('/x'), TBytes.Create(1),
    Header('Content-Type', 'text/plain'), FOptions);
  Expect<Boolean>(Pos('Content-Type: text/plain', FServer.Requests[0]) > 0)
    .ToBe(True);
  Expect<Integer>(Pos('Content-Type', FServer.Requests[1])).ToBe(0);
  { A GET stays the same request. }
  HTTPRequest('GET', FServer.URL('/x'), nil,
    Header('Content-Type', 'text/plain'), FOptions);
  Expect<Boolean>(Pos('Content-Type: text/plain', FServer.Requests[3]) > 0)
    .ToBe(True);
end;

procedure THTTPRequestTests.TestIPv6;
begin
  FreeAndNil(FServer);
  FServer := TScriptedHTTPServer.Create(True);
  ServeEach([ResponseText('200 OK', '', '')]);
  FOptions.OnExchange := FObserver.AddExchange;
  Expect<string>(Outcome(FServer.URL('/x'))).ToBe('200 ' + FServer.URL('/x'));
  Expect<Boolean>(Pos(LINE_END + 'Host: [::1]:' + IntToStr(FServer.Port) +
    LINE_END, FServer.Requests[0]) > 0).ToBe(True);
  Expect<string>(FObserver.Exchanges[0].RemoteAddress).ToBe('::1');
  Expect<Boolean>(Pos('EHTTPError: Failed to connect to [::1]:1 (',
    Outcome('http://[::1]:1/')) = 1).ToBe(True);
end;

procedure THTTPRequestTests.TestLocalhost;
begin
  FreeAndNil(FServer);
  FServer := TScriptedHTTPServer.Create(True);
  ServeEach([ResponseText('200 OK', '', '')]);
  { It tries 127.0.0.1 first, where the server's port refuses connections. }
  Expect<string>(Outcome(FServer.URL('/x', 'a.LocalHost.'))).ToBe('200 ' +
    FServer.URL('/x', 'a.LocalHost.'));
end;

procedure THTTPRequestTests.TestHeldPort;

  procedure ExpectHeld(const AIsIPv6: Boolean; const AHost: string);
  var
    Port: string;
  begin
    Port := IntToStr(FServer.Port);
    Expect<Boolean>(CanBindLoopback(AIsIPv6, FServer.Port)).ToBe(False);
    Expect<string>(Copy(Outcome('http://' + AHost + ':' + Port + '/'), 1,
      Length('EHTTPError: Failed to connect to ' + AHost + ':' + Port)))
      .ToBe('EHTTPError: Failed to connect to ' + AHost + ':' + Port);
  end;

begin
  ExpectHeld(True, '[::1]');
  FreeAndNil(FServer);
  FServer := TScriptedHTTPServer.Create(True);
  ExpectHeld(False, '127.0.0.1');
end;

procedure THTTPRequestTests.TestInvalidName;
begin
  FServer.Start;
  Expect<string>(Outcome('http://a.invalid/')).ToBe('EHTTPError: Failed to ' +
    'resolve host: a.invalid (an .invalid name never resolves)');
  Expect<string>(Outcome('http://[1:2]/')).ToBe(
    'EHTTPError: Invalid URL: invalid IPv6 address');
end;

procedure THTTPRequestTests.TestSilentAddress;
var
  Addresses: THTTPAddresses;
  Connection: THTTPConnection;
  Limits: THTTPRequestLimits;
begin
  FServer.Start;
  SetLength(Addresses, 2);
  { Reserved for documentation: whether it is refused at once or never
    answers depends on the machine's network. }
  TryParseIPAddress('192.0.2.1', Addresses[0].IP);
  Addresses[0].ScopeID := 0;
  Addresses[1] := ResolveHTTPHost('127.0.0.1')[0];
  Limits := THTTPRequestLimits.Create(TIMEOUT_MILLISECONDS, nil);
  try
    Connection := OpenHTTPConnection(Addresses, 'example.test', FServer.Port,
      Limits);
    Expect<string>(Connection.Address.Text).ToBe('127.0.0.1');
    Connection.Free;
  finally
    Limits.Free;
  end;
end;

procedure THTTPRequestTests.TestHeaderBytes;
var
  Answer, Request: AnsiString;
  Response: THTTPResponse;
  {$IFDEF HTTPCLIENT_UNICODE_STRINGS}
  Error: string;
  {$ENDIF}
begin
  { One byte for each character, both ways, never UTF-8 or a code page. }
  Answer := ResponseText('200 OK', 'X-Answer: ?' + LINE_END, '');
  Answer[Pos('?', Answer)] := AnsiChar($E9);
  ServeEach([Answer]);
  Response := HTTPGet(FServer.URL('/x'), Header('X-Question', Chr($E9)),
    FOptions);
  Expect<Integer>(Length(Response.Headers[0].Value)).ToBe(1);
  Expect<Integer>(Ord(Response.Headers[0].Value[1])).ToBe($E9);
  Request := FServer.Requests[0];
  Delete(Request, 1, Pos('X-Question: ', Request) + 11);
  Expect<Integer>(Ord(Request[1])).ToBe($E9);
  Expect<Integer>(Ord(Request[2])).ToBe(13);
  {$IFDEF HTTPCLIENT_UNICODE_STRINGS}
  Error := '';
  try
    HTTPGet(FServer.URL('/x'), Header('X-Question', WideChar($20AC)),
      FOptions);
  except
    on E: EHTTPError do Error := E.Message;
  end;
  Expect<string>(Error).ToBe(
    'HTTP header text has a character above U+00FF: U+20AC');
  Error := '';
  try
    HTTPPost(FServer.URL('/x'), nil, 'text/plain' + WideChar($20AC), nil,
      FOptions);
  except
    on E: EHTTPError do Error := E.Message;
  end;
  Expect<string>(Error).ToBe(
    'HTTP header text has a character above U+00FF: U+20AC');
  Expect<Integer>(FServer.RequestCount).ToBe(1);
  {$ENDIF}
end;

procedure THTTPRequestTests.SetupTests;
const
  IPV6_CASE = 'connects to an IPv6 address';
  LOCALHOST_CASE = 'localhost is IPv4 first, then IPv6';
  HELD_PORT_CASE = 'the scripted server has its port on both addresses';
  NO_IPV6_REASON = 'this machine has no IPv6 loopback address';
begin
  Test('sends every method it knows, in upper case only', TestMethods);
  Test('states the length of its content itself', TestContentLength);
  Test('a 303 keeps HEAD and makes any other method GET', TestSeeOther);
  Test('a redirect can be the answer or an error', TestRedirectModes);
  Test('a redirect past the limit is the answer or an error',
    TestRedirectLimit);
  Test('a response that names no target is the answer',
    TestLocationWithoutTarget);
  Test('interim responses are skipped, within the head limit',
    TestInterimResponses);
  Test('a chunked body may end with fields', TestTrailer);
  Test('a chunked body without its line ends fails', TestChunkEnd);
  Test('a host check sees each hop''s name, then its addresses',
    TestHostCheck);
  Test('connects to the addresses that are allowed', TestAddressCheck);
  Test('a method check can refuse a method alone', TestMethodHostCheck);
  Test('a cancelled request connects to nothing', TestCancelledBefore);
  Test('another thread ends a request that waits',
    TestCancelledWhileWaiting);
  Test('a request that takes too long has its own error', TestTimeout);
  Test('reports every hop with what it sent and received', TestExchanges);
  Test('reports the hop a request failed at', TestFailedExchange);
  Test('reads URLs with the program''s parser', TestURLParser);
  Test('refuses text that a program''s parser lets through',
    TestURLParserText);
  Test('a 303 drops the caller''s content type', TestSeeOtherContentType);
  if CanBindLoopback(True) then
  begin
    Test(IPV6_CASE, TestIPv6);
    Test(LOCALHOST_CASE, TestLocalhost);
    Test(HELD_PORT_CASE, TestHeldPort);
  end
  else
  begin
    Skip(IPV6_CASE, TestIPv6, NO_IPV6_REASON);
    Skip(LOCALHOST_CASE, TestLocalhost, NO_IPV6_REASON);
    Skip(HELD_PORT_CASE, TestHeldPort, NO_IPV6_REASON);
  end;
  Test('a name that never resolves is not looked up', TestInvalidName);
  Test('an address that is silent does not hold up the next',
    TestSilentAddress);
  Test('header text is bytes', TestHeaderBytes);
end;

begin
  TestRunnerProgram.AddSuite(THTTPRequestTests.Create('HTTPClient requests'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

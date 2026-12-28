program TCPRelay.Test;

{ The E2E relay (tests/support/Tests.TCPRelay.pas) must relay and count
  faithfully, and its teardown must stay bounded however the backend
  behaves: idle with no wake-up connection, during a backend connection
  that never completes, and while both copies are blocked. }

{$mode delphi}{$H+}

uses
  {$IFDEF UNIX}
  cthreads,
  BaseUnix,
  Sockets,
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  WinSock2,
  {$ENDIF}
  Classes,
  SysUtils,

  TestingPascalLibrary,
  Tests.ProcessSupport,
  Tests.RegistryHTTP,
  Tests.RegistryServer,
  Tests.TCPRelay;

const
  { TEST-NET-1 is never routed: a connection there never completes (or,
    without a route, fails at once). }
  UNROUTED_HOST = '192.0.2.1';
  TEARDOWN_BOUND_MILLISECONDS = 2000;
  FAILED_LISTENER_PROBE = '--failed-listener-probe';
  FAILED_LISTENER_TIMEOUT_MILLISECONDS = 5000;
  {$I LWPT.SocketFlags.inc}

type
  TTCPRelayTests = class(TTestSuite)
  private
    procedure CheckFailedListenerConstruction(const AFixture: string);
  public
    procedure SetupTests; override;
    procedure TestFailedRelayConstructionReportsError;
    procedure TestFailedFlooderConstructionReportsError;
    procedure TestRelaysAndCountsConnections;
    procedure TestIdleTeardownNeedsNoWakeConnection;
    procedure TestTeardownDuringAStalledBackendConnection;
    procedure TestStalledBackendConnectionIsBounded;
    procedure TestTeardownWhileCopiesAreBlocked;
    procedure TestReadinessThatDisappearsBeforeAccept;
    procedure TestTeardownWithSaturatedOutput;
  end;

  { A backend that accepts one connection and sends as fast as it can,
    polling a nonblocking socket so it stops on Terminate. }
  TFlooder = class(TThread)
  private
    FListen, FClient: TSocket;
    FPort: Word;
    FStarted: Boolean;
    {$IFDEF MSWINDOWS}
    FWinSockStarted: Boolean;
    {$ENDIF}
  protected
    procedure Execute; override;
  public
    constructor Create(const AListenPort: Word = 0);
    destructor Destroy; override;
    property Port: Word read FPort;
  end;

  { Takes the pending connection off the relay's listener after the
    relay saw it ready and before its own accept, once. }
  TAcceptThief = class
  public
    Taken: Integer;
    Stolen: TSocket;
    procedure Steal(ASender: TObject);
  end;

function TimedFree(ARelay: TTCPRelay): QWord;
var
  Started: QWord;
begin
  Started := GetTickCount64;
  ARelay.Free;
  Result := GetTickCount64 - Started;
end;

procedure TTCPRelayTests.TestRelaysAndCountsConnections;
var
  Backend: TRegistryTestServer;
  Relay: TTCPRelay;
  Response: TRawHTTPResponse;
begin
  Backend := TRegistryTestServer.Create([RegistryRoute('/x', 'text/plain',
    RawHTTPBytes('relayed'))], True);
  try
    Backend.Start;
    Relay := TTCPRelay.Create(Backend.Port);
    try
      Response := RawHTTPRequest(Relay.Port, 'GET', '/x', [], nil, False, 5000);
      Expect<Integer>(Response.Status).ToBe(200);
      Expect<string>(RawHTTPBodyText(Response)).ToBe('relayed');
      Response := RawHTTPRequest(Relay.Port, 'GET', '/x', [], nil, False, 5000);
      Expect<Integer>(Response.Status).ToBe(200);
      Expect<Integer>(Relay.Accepted).ToBe(2);
      Expect<Integer>(Relay.FailedConnects).ToBe(0);
    finally
      Relay.Free;
    end;
  finally
    Backend.Free;
  end;
end;

procedure TTCPRelayTests.TestIdleTeardownNeedsNoWakeConnection;
var
  Relay: TTCPRelay;
begin
  { Nothing ever connects, so an accept could only be interrupted by a
    wake-up connection; the relay polls instead and needs none. }
  Relay := TTCPRelay.Create(1);
  Sleep(100);
  Expect<Boolean>(TimedFree(Relay) < TEARDOWN_BOUND_MILLISECONDS).ToBe(True);
end;

procedure TTCPRelayTests.TestTeardownDuringAStalledBackendConnection;
var
  Relay: TTCPRelay;
  Client: TRawHTTPConnection;
  Started: QWord;
begin
  Relay := TTCPRelay.Create(9, UNROUTED_HOST);
  Relay.ConnectTimeoutMilliseconds := 60000;
  Client := TRawHTTPConnection.Create(Relay.Port);
  try
    Started := GetTickCount64;
    while (Relay.Accepted = 0) and (GetTickCount64 - Started < 5000) do Sleep(10);
    Expect<Integer>(Relay.Accepted).ToBe(1);
    { The backend connection is pending (or already failed): either way
      teardown must not wait for its 60-second bound. }
    Expect<Boolean>(TimedFree(Relay) < TEARDOWN_BOUND_MILLISECONDS).ToBe(True);
  finally
    Client.Free;
  end;
end;

procedure TTCPRelayTests.TestStalledBackendConnectionIsBounded;
var
  Relay: TTCPRelay;
  Client: TRawHTTPConnection;
  Started: QWord;
begin
  Relay := TTCPRelay.Create(9, UNROUTED_HOST);
  try
    Relay.ConnectTimeoutMilliseconds := 500;
    Client := TRawHTTPConnection.Create(Relay.Port);
    try
      Started := GetTickCount64;
      { The relay gives up on the backend and closes the client. }
      Client.ReadResponse(10000);
      Expect<Boolean>(GetTickCount64 - Started < 5000).ToBe(True);
      Expect<Integer>(Relay.FailedConnects).ToBe(1);
    finally
      Client.Free;
    end;
  finally
    Relay.Free;
  end;
end;

procedure TTCPRelayTests.TestTeardownWhileCopiesAreBlocked;
var
  Relay: TTCPRelay;
  Silent: TRegistryTestServer;
  Client: TRawHTTPConnection;
  Started: QWord;
begin
  { A backend whose listener is never served completes the connection in
    the kernel and never answers, leaving both copies blocked in receive. }
  Silent := TRegistryTestServer.Create(nil);
  try
    Relay := TTCPRelay.Create(Silent.Port);
    Client := TRawHTTPConnection.Create(Relay.Port);
    try
      Started := GetTickCount64;
      while (Relay.Accepted = 0) and (GetTickCount64 - Started < 5000) do Sleep(10);
      Sleep(200);
      Expect<Integer>(Relay.FailedConnects).ToBe(0);
      Expect<Boolean>(TimedFree(Relay) < TEARDOWN_BOUND_MILLISECONDS).ToBe(True);
    finally
      Client.Free;
    end;
  finally
    Silent.Free;
  end;
end;

function SocketValid(const ASocket: TSocket): Boolean;
begin
  {$IFDEF UNIX}
  Result := ASocket >= 0;
  {$ELSE}
  Result := ASocket <> INVALID_SOCKET;
  {$ENDIF}
end;

procedure CloseTestSocket(const ASocket: TSocket);
begin
  if not SocketValid(ASocket) then Exit;
  {$IFDEF UNIX}
  CloseSocket(ASocket);
  {$ELSE}
  WinSock2.closesocket(ASocket);
  {$ENDIF}
end;

function PollSocket(const ASocket: TSocket; const AWrite: Boolean): Boolean;
var
  Sets: TFDSet;
  Timeout: TTimeVal;
begin
  Timeout.tv_sec := 0;
  Timeout.tv_usec := 50000;
  {$IFDEF UNIX}
  fpFD_ZERO(Sets);
  fpFD_SET(ASocket, Sets);
  if AWrite then Result := fpSelect(ASocket + 1, nil, @Sets, nil, @Timeout) > 0
  else Result := fpSelect(ASocket + 1, @Sets, nil, nil, @Timeout) > 0;
  {$ELSE}
  FD_ZERO(Sets);
  FD_SET(ASocket, Sets);
  if AWrite then Result := WinSock2.select(0, nil, @Sets, nil, @Timeout) > 0
  else Result := WinSock2.select(0, @Sets, nil, nil, @Timeout) > 0;
  {$ENDIF}
end;

{ Darwin raises SIGPIPE on a send to a closed peer unless the socket opts
  out; elsewhere sends use MSG_NOSIGNAL instead. }
procedure PreventSigPipe(const ASocket: TSocket);
{$IFDEF DARWIN}
const
  SO_NOSIGPIPE_DARWIN = $1022;
var
  Enabled: LongInt;
{$ENDIF}
begin
  {$IFDEF DARWIN}
  Enabled := 1;
  if fpSetSockOpt(ASocket, SOL_SOCKET, SO_NOSIGPIPE_DARWIN, @Enabled,
    SizeOf(Enabled)) <> 0 then
    raise Exception.Create('test socket cannot suppress SIGPIPE');
  {$ENDIF}
end;

procedure SetNonblocking(const ASocket: TSocket);
{$IFDEF MSWINDOWS}
var
  Mode: u_long;
{$ENDIF}
begin
  {$IFDEF UNIX}
  fpFcntl(ASocket, F_SETFL, fpFcntl(ASocket, F_GETFL, 0) or O_NONBLOCK);
  {$ELSE}
  Mode := 1;
  WinSock2.ioctlsocket(ASocket, LongInt(FIONBIO), Mode);
  {$ENDIF}
end;

constructor TFlooder.Create(const AListenPort: Word);
var
  Address: {$IFDEF UNIX}TInetSockAddr{$ELSE}TSockAddrIn{$ENDIF};
  Length_: {$IFDEF UNIX}TSockLen{$ELSE}LongInt{$ENDIF};
  {$IFDEF MSWINDOWS}
  Data: TWSAData;
  {$ENDIF}
begin
  FreeOnTerminate := False;
  {$IFDEF UNIX}
  FClient := -1;
  {$ELSE}
  FClient := INVALID_SOCKET;
  {$ENDIF}
  FListen := FClient;
  inherited Create(True);
  {$IFDEF MSWINDOWS}
  if WSAStartup($0202, Data) <> 0 then
    raise Exception.Create('flooder WSAStartup failed');
  FWinSockStarted := True;
  {$ENDIF}
  {$IFDEF UNIX}
  FListen := fpSocket(AF_INET, SOCK_STREAM, 0);
  {$ELSE}
  FListen := WinSock2.socket(AF_INET, SOCK_STREAM, 0);
  {$ENDIF}
  FillChar(Address, SizeOf(Address), 0);
  Address.sin_family := AF_INET;
  Length_ := SizeOf(Address);
  {$IFDEF UNIX}
  Address.sin_addr := StrToNetAddr('127.0.0.1');
  Address.sin_port := htons(AListenPort);
  if (fpBind(FListen, @Address, SizeOf(Address)) <> 0)
    or (fpListen(FListen, 4) <> 0)
    or (fpGetSockName(FListen, @Address, @Length_) <> 0) then
    raise Exception.Create('flooder listen failed');
  FPort := ntohs(Address.sin_port);
  {$ELSE}
  Address.sin_addr.S_addr := WinSock2.inet_addr('127.0.0.1');
  Address.sin_port := WinSock2.htons(AListenPort);
  if (WinSock2.bind(FListen, PSockAddr(@Address), SizeOf(Address)) <> 0)
    or (WinSock2.listen(FListen, 4) <> 0)
    or (WinSock2.getsockname(FListen, Address, Length_) <> 0) then
    raise Exception.Create('flooder listen failed');
  FPort := WinSock2.ntohs(Address.sin_port);
  {$ENDIF}
  PreventSigPipe(FListen);
  SetNonblocking(FListen);
  Start;
  FStarted := True;
end;

procedure TFlooder.Execute;
var
  Chunk: array[0..65535] of Byte;
  Sent: Integer;
begin
  FillChar(Chunk, SizeOf(Chunk), $5a);
  while not Terminated and not SocketValid(FClient) do
    if PollSocket(FListen, False) then
    begin
      {$IFDEF UNIX}
      FClient := fpAccept(FListen, nil, nil);
      {$ELSE}
      FClient := WinSock2.accept(FListen, nil, nil);
      {$ENDIF}
      if SocketValid(FClient) then
      begin
        PreventSigPipe(FClient);
        SetNonblocking(FClient);
      end;
    end;
  while not Terminated do
  begin
    if not PollSocket(FClient, True) then Continue;
    {$IFDEF UNIX}
    Sent := fpSend(FClient, @Chunk[0], SizeOf(Chunk), SilentSendFlag);
    {$ELSE}
    Sent := WinSock2.send(FClient, Chunk[0], SizeOf(Chunk), 0);
    {$ENDIF}
    { A closed relay gives EPIPE or a reset; stop flooding. }
    if Sent = 0 then Exit;
    if Sent < 0 then
    begin
      {$IFDEF UNIX}
      if (fpGetErrNo <> ESysEAGAIN) and (fpGetErrNo <> ESysEWOULDBLOCK)
        and (fpGetErrNo <> ESysEINTR) then Exit;
      {$ELSE}
      if WSAGetLastError <> WSAEWOULDBLOCK then Exit;
      {$ENDIF}
    end;
  end;
end;

destructor TFlooder.Destroy;
begin
  if FStarted then
  begin
    Terminate;
    WaitFor;
  end;
  CloseTestSocket(FClient);
  CloseTestSocket(FListen);
  {$IFDEF MSWINDOWS}
  if FWinSockStarted then WSACleanup;
  {$ENDIF}
  inherited Destroy;
end;

procedure TTCPRelayTests.TestTeardownWithSaturatedOutput;
var
  Flooder: TFlooder;
  Relay: TTCPRelay;
  Client: TRawHTTPConnection;
  Started: QWord;
begin
  { The backend floods and the client never reads: the copy toward the
    client fills every buffer and finds its destination full. Teardown
    must still end it at once. }
  Flooder := TFlooder.Create;
  try
    Relay := TTCPRelay.Create(Flooder.Port);
    Client := TRawHTTPConnection.Create(Relay.Port);
    try
      Started := GetTickCount64;
      while (Relay.SendStalls = 0) and (GetTickCount64 - Started < 10000) do
        Sleep(20);
      Expect<Boolean>(Relay.SendStalls > 0).ToBe(True);
      Expect<Boolean>(TimedFree(Relay) < TEARDOWN_BOUND_MILLISECONDS).ToBe(True);
    finally
      Client.Free;
    end;
  finally
    Flooder.Free;
  end;
end;

procedure TAcceptThief.Steal(ASender: TObject);
var
  Relay: TTCPRelay;
begin
  if Taken > 0 then Exit;
  Relay := TTCPRelay(ASender);
  {$IFDEF UNIX}
  Stolen := fpAccept(Relay.ListenSocket, nil, nil);
  {$ELSE}
  Stolen := WinSock2.accept(Relay.ListenSocket, nil, nil);
  {$ENDIF}
  Inc(Taken);
end;

procedure TTCPRelayTests.TestReadinessThatDisappearsBeforeAccept;
var
  Relay: TTCPRelay;
  Thief: TAcceptThief;
  Client: TRawHTTPConnection;
  Started: QWord;
begin
  Thief := TAcceptThief.Create;
  try
    Relay := TTCPRelay.Create(1);
    Relay.BeforeAccept := Thief.Steal;
    Client := TRawHTTPConnection.Create(Relay.Port);
    try
      Started := GetTickCount64;
      while (Thief.Taken = 0) and (GetTickCount64 - Started < 5000) do Sleep(10);
      Expect<Integer>(Thief.Taken).ToBe(1);
      Sleep(200);
      { The relay's accept found nothing and did not block, so it counted
        nothing and tears down at once. }
      Expect<Integer>(Relay.Accepted).ToBe(0);
      Expect<Boolean>(TimedFree(Relay) < TEARDOWN_BOUND_MILLISECONDS).ToBe(True);
    finally
      Client.Free;
    end;
    {$IFDEF UNIX}
    if Thief.Stolen >= 0 then CloseSocket(Thief.Stolen);
    {$ELSE}
    if Thief.Stolen <> INVALID_SOCKET then WinSock2.closesocket(Thief.Stolen);
    {$ENDIF}
  finally
    Thief.Free;
  end;
end;

procedure RunFailedListenerProbe(const AFixture: string; const APort: Word);
begin
  try
    if AFixture = 'relay' then TTCPRelay.Create(1, '127.0.0.1', APort).Free
    else TFlooder.Create(APort).Free;
  except
    on E: Exception do
    begin
      WriteLn(ErrOutput, E.Message);
      ExitCode := 1;
    end;
  end;
end;

procedure TTCPRelayTests.CheckFailedListenerConstruction(const AFixture: string);
var
  Code: Integer;
  Output: string;
  Relay: TTCPRelay;
begin
  Relay := TTCPRelay.Create(1);
  try
    Code := RunChildCommand('', ExpandFileName(ParamStr(0)),
      [FAILED_LISTENER_PROBE, AFixture, IntToStr(Relay.Port)], Output,
      FAILED_LISTENER_TIMEOUT_MILLISECONDS);
    Expect<string>(Trim(Output)).ToBe(AFixture + ' listen failed');
    Expect<Integer>(Code).ToBe(1);
  finally
    Relay.Free;
  end;
end;

procedure TTCPRelayTests.TestFailedRelayConstructionReportsError;
begin
  CheckFailedListenerConstruction('relay');
end;

procedure TTCPRelayTests.TestFailedFlooderConstructionReportsError;
begin
  CheckFailedListenerConstruction('flooder');
end;

procedure TTCPRelayTests.SetupTests;
begin
  Test('a relay constructor reports its occupied-port error',
    TestFailedRelayConstructionReportsError);
  Test('a flooder constructor reports its occupied-port error',
    TestFailedFlooderConstructionReportsError);
  Test('relays bytes unchanged and counts connections', TestRelaysAndCountsConnections);
  Test('idle teardown needs no wake-up connection', TestIdleTeardownNeedsNoWakeConnection);
  Test('teardown does not wait for a stalled backend connection',
    TestTeardownDuringAStalledBackendConnection);
  Test('a backend connection that never completes is bounded',
    TestStalledBackendConnectionIsBounded);
  Test('teardown ends copies blocked on an idle backend',
    TestTeardownWhileCopiesAreBlocked);
  Test('readiness that disappears before accept never blocks the relay',
    TestReadinessThatDisappearsBeforeAccept);
  Test('teardown ends a copy whose destination stopped reading',
    TestTeardownWithSaturatedOutput);
end;

begin
  if (ParamCount = 3) and (ParamStr(1) = FAILED_LISTENER_PROBE) then
  begin
    RunFailedListenerProbe(ParamStr(2), StrToInt(ParamStr(3)));
    Exit;
  end;
  TestRunnerProgram.AddSuite(TTCPRelayTests.Create('e2e tcp relay'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

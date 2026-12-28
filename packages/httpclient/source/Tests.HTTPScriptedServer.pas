{ Tests.HTTPScriptedServer — a loopback HTTP server that answers from a
  script: which responses each of its connections sends, one for every request
  it reads, before it closes the connection.

    Server := TScriptedHTTPServer.Create;
    try
      Server.AddConnection([Redirect, Answer]);
      Server.Start;
      HTTPGet(Server.URL('/x'), nil);
      Server.Stop;
      // Server.Requests[0], Server.Requests[1]
    finally
      Server.Free;
    end;

  Tests.HTTPMockServer serves one connection, or two in a row, with one
  response each and control over how its bytes are written; this one is for
  requests that make several hops or share a connection. }

unit Tests.HTTPScriptedServer;

{$mode delphi}{$H+}

interface

uses
  Classes,
  SysUtils
  {$IFDEF UNIX}, Sockets {$ENDIF}
  {$IFDEF MSWINDOWS}, WinSock2 {$ENDIF};

type
  TScriptedHTTPServer = class(TThread)
  private
    FListener: TSocket;
    { FHeld has the port on the other loopback address and is connected to
      FHeldPeer. A connection to that port is refused. macOS, OpenBSD and
      NetBSD would ignore one to a socket that is only bound. }
    FHeld: TSocket;
    FHeldPeer: TSocket;
    FJoined: Boolean;
    FHost: string;
    FPort: Word;
    FConnections: array of array of AnsiString;
    FStaysOpen: Boolean;
    FRequests: array of AnsiString;
    FAcceptedCount: Integer;
    function GetRequest(const AIndex: Integer): string;
    function GetRequestCount: Integer;
    function Receive(const ASocket: TSocket; var ABytes: AnsiString): Boolean;
    function ReadRequest(const ASocket: TSocket;
      var APending: AnsiString): Boolean;
    procedure Send(const ASocket: TSocket; const ABytes: AnsiString);
    procedure Serve(const ASocket: TSocket; const AIndex: Integer);
    function WaitForInput(const ASocket: TSocket): Boolean;
  protected
    procedure Execute; override;
  public
    { Listens on a free port, on ::1 with AIsIPv6, and holds that port on the
      other loopback address: connections to it there are refused, and no
      other program gets it. One that sets SO_REUSEADDR can still take it on
      macOS and the BSDs. Without the other address there is no hold. }
    constructor Create(const AIsIPv6: Boolean = False);
    destructor Destroy; override;
    { The next connection reads one request for each of AResponses and sends
      it. }
    procedure AddConnection(const AResponses: array of AnsiString);
    { Ends the script; every property below is then safe to read. }
    procedure Stop;
    function URL(const APath: string; const AHost: string = ''): string;
    { A connection stays open after its last response until the client closes
      it or the server stops. }
    property StaysOpen: Boolean read FStaysOpen write FStaysOpen;
    property Port: Word read FPort;
    { Everything received, whole requests in the order they arrived. }
    property Requests[const AIndex: Integer]: string read GetRequest;
    property RequestCount: Integer read GetRequestCount;
    property AcceptedCount: Integer read FAcceptedCount;
  end;

const
  LINE_END = #13#10;

{ A response with a Content-Length of its own. AFields ends with a line end,
  or is empty. }
function ResponseText(const AStatus, AFields, ABody: string): AnsiString;
{ Whether a socket can have APort on 127.0.0.1, or on ::1 with AIsIPv6. With
  port 0: whether the machine has that address. }
function CanBindLoopback(const AIsIPv6: Boolean;
  const APort: Word = 0): Boolean;

implementation

uses
  HTTPClient.SocketSupport;

const
  { How often the server looks whether it was stopped. }
  STOP_POLL_MILLISECONDS = 20;
  LISTEN_BACKLOG = 16;
  { For a port that is free on 127.0.0.1 and on ::1. }
  PORT_ATTEMPTS = 50;
  NO_SOCKET = {$IFDEF UNIX}-1{$ELSE}INVALID_SOCKET{$ENDIF};

function ResponseText(const AStatus, AFields, ABody: string): AnsiString;
begin
  Result := 'HTTP/1.1 ' + AStatus + LINE_END + AFields + 'Content-Length: ' +
    IntToStr(Length(ABody)) + LINE_END + LINE_END + ABody;
end;

procedure CloseServerSocket(const ASocket: TSocket);
begin
  if ASocket = NO_SOCKET then
    Exit;
  {$IFDEF UNIX}
  CloseSocket(ASocket);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  WinSock2.closesocket(ASocket);
  {$ENDIF}
end;

function ListenOn(const ASocket: TSocket): Boolean;
begin
  {$IFDEF UNIX}
  Result := fpListen(ASocket, LISTEN_BACKLOG) = 0;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Result := WinSock2.listen(ASocket, LISTEN_BACKLOG) = 0;
  {$ENDIF}
end;

{ Binds a new socket to the family's loopback address. APort is the port, or 0
  for a free one, whose number it then returns. With APeerPort it also
  connects the socket to that port on the same address. }
function BindLoopback(const AIsIPv6: Boolean; var APort: Word;
  out ASocket: TSocket; const APeerPort: Word = 0): Boolean;
const
  LOOPBACK_IPV4: array[0..3] of Byte = (127, 0, 0, 1);
var
  Bytes: array[0..27] of Byte;
  {$IFDEF UNIX}
  Address4: TInetSockAddr absolute Bytes;
  Address6: TInetSockAddr6 absolute Bytes;
  Size: TSockLen;
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Address4: TSockAddrIn absolute Bytes;
  Address6: TSockAddrIn6 absolute Bytes;
  Size: LongInt;
  {$ENDIF}
  Family: Integer;
begin
  FillChar(Bytes, SizeOf(Bytes), 0);
  if AIsIPv6 then
  begin
    Family := AF_INET6;
    Size := SizeOf(Address6);
    Address6.sin6_family := Family;
    PByte(@Address6.sin6_addr)[15] := 1;
  end
  else
  begin
    Family := AF_INET;
    Size := SizeOf(Address4);
    Address4.sin_family := Family;
    Move(LOOPBACK_IPV4, Address4.sin_addr, SizeOf(LOOPBACK_IPV4));
  end;
  { Both families keep it in the same place. }
  Address4.sin_port := htons(APort);
  {$IFDEF UNIX}
  ASocket := fpSocket(Family, SOCK_STREAM, 0);
  Result := (ASocket >= 0) and (fpBind(ASocket, @Bytes, Size) = 0) and
    (fpGetSockName(ASocket, @Bytes, @Size) = 0);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  ASocket := WinSock2.socket(Family, SOCK_STREAM, 0);
  Result := (ASocket <> INVALID_SOCKET) and
    (WinSock2.bind(ASocket, PSockAddr(@Bytes), Size) = 0) and
    (WinSock2.getsockname(ASocket, PSockAddr(@Bytes)^, Size) = 0);
  {$ENDIF}
  if Result then
    APort := ntohs(Address4.sin_port);
  if Result and (APeerPort <> 0) then
  begin
    Address4.sin_port := htons(APeerPort);
    {$IFDEF UNIX}
    Result := fpConnect(ASocket, @Bytes, Size) = 0;
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    Result := WinSock2.connect(ASocket, PSockAddr(@Bytes), Size) = 0;
    {$ENDIF}
  end;
  if not Result then
  begin
    CloseServerSocket(ASocket);
    ASocket := NO_SOCKET;
  end;
end;

function CanBindLoopback(const AIsIPv6: Boolean; const APort: Word): Boolean;
var
  Port: Word;
  Probe: TSocket;
begin
  Port := APort;
  Result := BindLoopback(AIsIPv6, Port, Probe);
  CloseServerSocket(Probe);
end;

constructor TScriptedHTTPServer.Create(const AIsIPv6: Boolean);
var
  Attempts: Integer;
  IsReady: Boolean;
  PeerPort: Word;
begin
  FListener := NO_SOCKET;
  FHeld := NO_SOCKET;
  FHeldPeer := NO_SOCKET;
  inherited Create(True);
  FHost := '127.0.0.1';
  if AIsIPv6 then
    FHost := '[::1]';
  { It stays 0 on a machine without the other address. }
  PeerPort := 0;
  if BindLoopback(not AIsIPv6, PeerPort, FHeldPeer) and
     not ListenOn(FHeldPeer) then
    raise Exception.Create('no loopback listener beside ' + FHost);
  { A client that is given localhost tries both addresses, and another program
    can have the port on the one this server is not on. Then take another
    port. }
  Attempts := 0;
  repeat
    Inc(Attempts);
    CloseServerSocket(FListener);
    FPort := 0;
    IsReady := BindLoopback(AIsIPv6, FPort, FListener) and
      ((PeerPort = 0) or
      BindLoopback(not AIsIPv6, FPort, FHeld, PeerPort));
  until IsReady or (Attempts = PORT_ATTEMPTS);
  if not IsReady or not ListenOn(FListener) then
    raise Exception.Create('no loopback listener on ' + FHost);
end;

destructor TScriptedHTTPServer.Destroy;
begin
  Stop;
  CloseServerSocket(FListener);
  CloseServerSocket(FHeld);
  CloseServerSocket(FHeldPeer);
  inherited;
end;

procedure TScriptedHTTPServer.AddConnection(
  const AResponses: array of AnsiString);
var
  I: Integer;
begin
  SetLength(FConnections, Length(FConnections) + 1);
  SetLength(FConnections[High(FConnections)], Length(AResponses));
  for I := 0 to High(AResponses) do
    FConnections[High(FConnections)][I] := AResponses[I];
end;

procedure TScriptedHTTPServer.Stop;
begin
  Terminate;
  { A thread can be joined only once. }
  if Suspended or FJoined then
    Exit;
  WaitFor;
  FJoined := True;
end;

function TScriptedHTTPServer.URL(const APath, AHost: string): string;
begin
  if AHost = '' then
    Result := FHost
  else
    Result := AHost;
  Result := 'http://' + Result + ':' + IntToStr(FPort) + APath;
end;

function TScriptedHTTPServer.GetRequest(const AIndex: Integer): string;
begin
  Result := string(FRequests[AIndex]);
end;

function TScriptedHTTPServer.GetRequestCount: Integer;
begin
  Result := Length(FRequests);
end;

function TScriptedHTTPServer.WaitForInput(const ASocket: TSocket): Boolean;
begin
  Result := False;
  while not Terminated and not Result do
    Result := PollSocketOnce(ASocket, True, False,
      STOP_POLL_MILLISECONDS) > 0;
end;

function TScriptedHTTPServer.Receive(const ASocket: TSocket;
  var ABytes: AnsiString): Boolean;
var
  Buffer: array[0..8191] of Byte;
  Count, Start: Integer;
begin
  if not WaitForInput(ASocket) then
    Exit(False);
  {$IFDEF UNIX}
  Count := fpRecv(ASocket, @Buffer, SizeOf(Buffer), 0);
  {$ENDIF}
  {$IFDEF MSWINDOWS}
  Count := WinSock2.recv(ASocket, Buffer, SizeOf(Buffer), 0);
  {$ENDIF}
  Result := Count > 0;
  if not Result then
    Exit;
  Start := Length(ABytes);
  SetLength(ABytes, Start + Count);
  Move(Buffer, ABytes[Start + 1], Count);
end;

{ Moves one whole request from the front of APending to FRequests. }
function TScriptedHTTPServer.ReadRequest(const ASocket: TSocket;
  var APending: AnsiString): Boolean;
const
  LENGTH_FIELD = #10'content-length:';
var
  FieldAt, RequestLength: Integer;
  Head: string;
begin
  while Pos(LINE_END + LINE_END, APending) = 0 do
    if not Receive(ASocket, APending) then
      Exit(False);
  RequestLength := Pos(LINE_END + LINE_END, APending) + 3;
  Head := LowerCase(Copy(APending, 1, RequestLength));
  FieldAt := Pos(LENGTH_FIELD, Head);
  if FieldAt > 0 then
  begin
    Delete(Head, 1, FieldAt + Length(LENGTH_FIELD) - 1);
    Inc(RequestLength, StrToInt(Trim(Copy(Head, 1, Pos(#13, Head) - 1))));
  end;
  while Length(APending) < RequestLength do
    if not Receive(ASocket, APending) then
      Exit(False);
  SetLength(FRequests, Length(FRequests) + 1);
  FRequests[High(FRequests)] := Copy(APending, 1, RequestLength);
  Delete(APending, 1, RequestLength);
  Result := True;
end;

procedure TScriptedHTTPServer.Send(const ASocket: TSocket;
  const ABytes: AnsiString);
var
  Count, Sent: Integer;
begin
  Sent := 0;
  while Sent < Length(ABytes) do
  begin
    Count := SendSocketBytes(ASocket, @ABytes[Sent + 1],
      Length(ABytes) - Sent);
    if Count <= 0 then
      Exit;
    Inc(Sent, Count);
  end;
end;

procedure TScriptedHTTPServer.Serve(const ASocket: TSocket;
  const AIndex: Integer);
var
  Pending, Response: AnsiString;
begin
  Pending := '';
  if AIndex <= High(FConnections) then
    for Response in FConnections[AIndex] do
    begin
      if not ReadRequest(ASocket, Pending) then
        Exit;
      Send(ASocket, Response);
    end;
  if FStaysOpen then
    while Receive(ASocket, Pending) do;
end;

procedure TScriptedHTTPServer.Execute;
var
  Socket: TSocket;
begin
  while WaitForInput(FListener) do
  begin
    {$IFDEF UNIX}
    Socket := fpAccept(FListener, nil, nil);
    {$ENDIF}
    {$IFDEF MSWINDOWS}
    Socket := WinSock2.accept(FListener, nil, nil);
    {$ENDIF}
    Inc(FAcceptedCount);
    try
      Serve(Socket, FAcceptedCount - 1);
    finally
      CloseServerSocket(Socket);
    end;
  end;
end;

{$IFDEF MSWINDOWS}
var
  WinSockData: TWSAData;

initialization
  if WSAStartup($0202, WinSockData) <> 0 then
    raise Exception.Create('WSAStartup failed');

finalization
  WSACleanup;
{$ENDIF}

end.

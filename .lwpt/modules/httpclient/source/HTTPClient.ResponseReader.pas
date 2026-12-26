unit HTTPClient.ResponseReader;

{ Reading one HTTP/1.1 response (RFC 9112) off a connection. }

{$I Shared.inc}

interface

uses
  SysUtils,

  HTTPClient.Connection,
  HTTPClient.Limits,
  HTTPClient.Recorder,
  HTTPClient.Types;

const
  { How much one receive asks for: a whole TLS record. }
  HTTP_RECEIVE_BYTES = 16 * 1024;

type
  THTTPResponseReader = class
  private
    FConnection: THTTPConnection;
    FLimits: THTTPRequestLimits;
    FRecorder: THTTPExchangeRecorder;
    FMaxHeaderBytes: Integer;
    FMaxBodyBytes: Integer;
    { What arrived and was not read yet, FPending[0..FPendingCount - 1].
      Bytes throughout, never text: a body can hold any of them. }
    FPending: TBytes;
    FPendingCount: Integer;
    FHasAnswered: Boolean;
    FResponse: THTTPResponse;
    { The body so far, FResponse.Body[0..FBodyCount - 1]. }
    FBodyCount: Integer;

    function Fill: Boolean;
    function PendingLength(const AEnd: array of Byte; const ALimit: Integer;
      const AEndedError, ALimitError: string): Integer;
    function TakeText(const ALength, AEndLength: Integer): string;
    procedure RequireBodyRoom(const ALength: Int64);
    procedure TakeBody(const ALength: Integer);
    procedure ReadHead;
    procedure ReadBody;
    procedure ReadChunkedBody;
    procedure ReadChunk(const ALength: Int64);
    procedure ReadTrailer;
    procedure ReadBodyOfLength(const ALength: Integer);
    procedure ReadBodyToEnd;
  public
    { AOptions limits the head and the body. }
    constructor Create(const AConnection: THTTPConnection;
      const AOptions: THTTPRequestOptions; const ALimits: THTTPRequestLimits;
      const ARecorder: THTTPExchangeRecorder);
    { The final response to a request with AMethod, after any interim ones.
      A redirect's body is left unread with ASkipRedirectBody. Leaves
      FinalURL and Redirected to the caller. }
    function Read(const AMethod: string;
      const ASkipRedirectBody: Boolean): THTTPResponse;
  end;

implementation

uses
  Math;

const
  CARRIAGE_RETURN = 13;
  LINE_FEED = 10;
  LINE_END: array[0..1] of Byte = (CARRIAGE_RETURN, LINE_FEED);
  HEAD_END: array[0..3] of Byte = (CARRIAGE_RETURN, LINE_FEED,
    CARRIAGE_RETURN, LINE_FEED);
  CRLF = #13#10;
  STATUS_LINE_PREFIX = 'HTTP/';
  TRUNCATED_CHUNKED_ERROR = 'Invalid HTTP response: truncated chunked body';
  MALFORMED_CHUNKED_ERROR = 'Invalid HTTP response: malformed chunked body';

{ Digits of ABase, 10 or 16, and nothing else. False for a number above
  High(Int64), too. }
function TryParseLength(const AText: string; const ABase: Integer;
  out ALength: Int64): Boolean;
var
  Digit, I: Integer;
begin
  ALength := 0;
  Result := False;
  for I := 1 to Length(AText) do
  begin
    case AText[I] of
      '0'..'9': Digit := Ord(AText[I]) - Ord('0');
      'a'..'f': Digit := Ord(AText[I]) - Ord('a') + 10;
      'A'..'F': Digit := Ord(AText[I]) - Ord('A') + 10;
    else
      Exit;
    end;
    if (Digit >= ABase) or (ALength > (High(Int64) - Digit) div ABase) then
      Exit;
    ALength := ALength * ABase + Digit;
  end;
  Result := AText <> '';
end;

function TryGetContentLength(const AHeaders: THTTPHeaders;
  out ALength: Int64): Boolean;
var
  Header: THTTPHeader;
  FieldLength: Int64;
begin
  Result := False;
  ALength := 0;
  for Header in AHeaders do
    if Header.Name = 'content-length' then
    begin
      if not TryParseLength(Header.Value, 10, FieldLength) then
        raise EHTTPError.CreateFmt('Invalid HTTP Content-Length: %s',
          [Header.Value]);
      if Result and (FieldLength <> ALength) then
        raise EHTTPError.Create(
          'Invalid HTTP response: conflicting Content-Length headers');
      ALength := FieldLength;
      Result := True;
    end;
end;

function ParseHeaderLine(const ALine: string): THTTPHeader;
var
  Colon: Integer;
begin
  Colon := Pos(':', ALine);
  if Colon = 0 then
    Colon := Length(ALine) + 1;
  Result.Name := LowerCase(Trim(Copy(ALine, 1, Colon - 1)));
  Result.Value := Trim(Copy(ALine, Colon + 1, Length(ALine)));
end;

{ The start of ALines up to CRLF, which it is removed with. }
function TakeLine(var ALines: string): string;
var
  LineEnd: Integer;
begin
  LineEnd := Pos(CRLF, ALines);
  if LineEnd = 0 then
    LineEnd := Length(ALines) + 1;
  Result := Copy(ALines, 1, LineEnd - 1);
  ALines := Copy(ALines, LineEnd + Length(CRLF), Length(ALines));
end;

{ A field line (RFC 9112 section 5): a token, a colon and a value without
  CR, LF or NUL. }
function IsFieldLine(const ALine: string): Boolean;
var
  Colon, I: Integer;
begin
  Colon := Pos(':', ALine);
  if Colon <= 1 then
    Exit(False);
  for I := 1 to Colon - 1 do
    case ALine[I] of
      '!', '#'..'''', '*', '+', '-', '.', '0'..'9', 'A'..'Z', '^'..'z', '|',
      '~':;
    else
      Exit(False);
    end;
  for I := Colon + 1 to Length(ALine) do
    case ALine[I] of
      #0, #10, #13: Exit(False);
    end;
  Result := True;
end;

constructor THTTPResponseReader.Create(const AConnection: THTTPConnection;
  const AOptions: THTTPRequestOptions; const ALimits: THTTPRequestLimits;
  const ARecorder: THTTPExchangeRecorder);
begin
  inherited Create;
  FConnection := AConnection;
  FMaxHeaderBytes := AOptions.MaxResponseHeaderBytes;
  FMaxBodyBytes := Integer(AOptions.MaxResponseBodyBytes);
  FLimits := ALimits;
  FRecorder := ARecorder;
end;

{ Waits for more bytes. False when the peer ended the connection. }
function THTTPResponseReader.Fill: Boolean;
var
  Buffer: array[0..HTTP_RECEIVE_BYTES - 1] of Byte;
  Count: Integer;
begin
  Count := FConnection.Receive(Buffer, FLimits);
  Result := Count > 0;
  if not Result then
    Exit;
  if not FHasAnswered then
    FRecorder.BeginStep(hesReceive);
  FHasAnswered := True;
  if Length(FPending) - FPendingCount < Count then
    SetLength(FPending, Max(FPendingCount + Count, 2 * Length(FPending)));
  Move(Buffer[0], FPending[FPendingCount], Count);
  Inc(FPendingCount, Count);
end;

{ How many bytes come before AEnd, reading on until it arrives. With AEnd they
  may be no more than ALimit. }
function THTTPResponseReader.PendingLength(const AEnd: array of Byte;
  const ALimit: Integer; const AEndedError, ALimitError: string): Integer;
begin
  Result := 0;
  repeat
    while Result <= FPendingCount - Length(AEnd) do
    begin
      if CompareMem(@FPending[Result], @AEnd[0], Length(AEnd)) then
      begin
        if Result > ALimit - Length(AEnd) then
          raise EHTTPError.Create(ALimitError);
        Exit;
      end;
      Inc(Result);
    end;
    if FPendingCount >= ALimit then
      raise EHTTPError.Create(ALimitError);
  until not Fill;
  raise EHTTPError.Create(AEndedError);
end;

{ Reads ALength pending bytes and the AEndLength that end them, one
  character for each byte. }
function THTTPResponseReader.TakeText(const ALength,
  AEndLength: Integer): string;
var
  I: Integer;
begin
  Result := '';
  SetLength(Result, ALength);
  for I := 0 to ALength - 1 do
    Result[I + 1] := Char(FPending[I]);
  Dec(FPendingCount, ALength + AEndLength);
  if FPendingCount > 0 then
    Move(FPending[ALength + AEndLength], FPending[0], FPendingCount);
end;

procedure THTTPResponseReader.RequireBodyRoom(const ALength: Int64);
begin
  if ALength > FMaxBodyBytes - FBodyCount then
    raise EHTTPResponseTooLarge.CreateFmt(
      'HTTP response body exceeds configured limit of %d bytes',
      [FMaxBodyBytes]);
end;

{ Moves the first ALength pending bytes to the body. }
procedure THTTPResponseReader.TakeBody(const ALength: Integer);
begin
  if ALength = 0 then
    Exit;
  RequireBodyRoom(ALength);
  if Length(FResponse.Body) - FBodyCount < ALength then
    { Doubling, so a long body is not copied for every part of it. }
    SetLength(FResponse.Body, Max(FBodyCount + ALength,
      Integer(Min(2 * Int64(FBodyCount), FMaxBodyBytes))));
  Move(FPending[0], FResponse.Body[FBodyCount], ALength);
  Inc(FBodyCount, ALength);
  Dec(FPendingCount, ALength);
  if FPendingCount > 0 then
    Move(FPending[ALength], FPending[0], FPendingCount);
end;

{ Reads the final head. The limit holds for it and the interim ones before it
  together, so that a server cannot send those without end. }
procedure THTTPResponseReader.ReadHead;
var
  Head, Protocol, StatusLine: string;
  HeadBytes, HeadLength, Space: Integer;
begin
  HeadBytes := 0;
  repeat
    HeadLength := PendingLength(HEAD_END, FMaxHeaderBytes - HeadBytes,
      'Invalid HTTP response: no header terminator',
      Format('HTTP response headers exceed configured limit of %d bytes',
      [FMaxHeaderBytes]));
    Inc(HeadBytes, HeadLength + Length(HEAD_END));
    Head := TakeText(HeadLength, Length(HEAD_END));

    StatusLine := TakeLine(Head);
    Space := Pos(' ', StatusLine);
    if Space = 0 then
      Space := Length(StatusLine) + 1;
    Protocol := Copy(StatusLine, 1, Space - 1);
    StatusLine := Copy(StatusLine, Space + 1, Length(StatusLine));
    Space := Pos(' ', StatusLine);
    if Space = 0 then
      Space := Length(StatusLine) + 1;
    FResponse.StatusCode := StrToIntDef(Copy(StatusLine, 1, Space - 1), 0);
    FResponse.StatusText := Copy(StatusLine, Space + 1, Length(StatusLine));
    if FResponse.StatusCode = HTTP_STATUS_SWITCHING_PROTOCOLS then
      raise EHTTPError.Create(
        'Invalid HTTP response: an upgrade no request asked for');
  until not IsHTTPInterimStatus(FResponse.StatusCode);

  while Head <> '' do
  begin
    SetLength(FResponse.Headers, Length(FResponse.Headers) + 1);
    FResponse.Headers[High(FResponse.Headers)] :=
      ParseHeaderLine(TakeLine(Head));
  end;
  if Copy(Protocol, 1, Length(STATUS_LINE_PREFIX)) <> STATUS_LINE_PREFIX then
    Protocol := '';
  FRecorder.SetResponse(Protocol, FResponse,
    HeadLength + Length(HEAD_END));
end;

procedure THTTPResponseReader.ReadBody;
var
  DeclaredLength: Int64;
  TransferEncoding: string;
begin
  if TryGetHTTPHeader(FResponse.Headers, 'transfer-encoding',
     TransferEncoding) and
     (Pos('chunked', LowerCase(TransferEncoding)) > 0) then
    ReadChunkedBody
  else if TryGetContentLength(FResponse.Headers, DeclaredLength) then
  begin
    RequireBodyRoom(DeclaredLength);
    ReadBodyOfLength(Integer(DeclaredLength));
  end
  else
    ReadBodyToEnd;
end;

procedure THTTPResponseReader.ReadChunkedBody;
var
  ChunkLength: Int64;
  Line: string;
  Semicolon: Integer;
begin
  repeat
    Line := TakeText(PendingLength(LINE_END,
      FMaxHeaderBytes + Length(LINE_END), TRUNCATED_CHUNKED_ERROR,
      Format('HTTP chunk-size line exceeds configured limit of %d bytes',
      [FMaxHeaderBytes])), Length(LINE_END));
    Semicolon := Pos(';', Line);
    if Semicolon > 0 then
      SetLength(Line, Semicolon - 1);
    Line := Trim(Line);
    if not TryParseLength(Line, 16, ChunkLength) then
      raise EHTTPError.CreateFmt('Invalid HTTP chunk size: %s', [Line]);
    RequireBodyRoom(ChunkLength);
    if ChunkLength > 0 then
      ReadChunk(ChunkLength);
  until ChunkLength = 0;
  ReadTrailer;
end;

procedure THTTPResponseReader.ReadChunk(const ALength: Int64);
var
  Part, Remaining: Integer;
begin
  { The chunk with its CRLF must fit an Integer, even when the caller permits
    that body. }
  if ALength > High(Integer) - Length(LINE_END) then
    raise EHTTPError.CreateFmt(
      'HTTP chunk size exceeds supported frame limit of %d bytes',
      [High(Integer) - Length(LINE_END)]);
  Remaining := Integer(ALength);
  while Remaining > 0 do
  begin
    if (FPendingCount = 0) and not Fill then
      raise EHTTPError.Create(TRUNCATED_CHUNKED_ERROR);
    Part := Min(FPendingCount, Remaining);
    TakeBody(Part);
    Dec(Remaining, Part);
  end;
  while FPendingCount < Length(LINE_END) do
    if not Fill then
      raise EHTTPError.Create(TRUNCATED_CHUNKED_ERROR);
  if TakeText(Length(LINE_END), 0) <> CRLF then
    raise EHTTPError.Create(MALFORMED_CHUNKED_ERROR);
end;

{ The field lines after the last chunk, which are checked and dropped, and the
  empty line that ends the message (RFC 9112 section 7.1.2). }
procedure THTTPResponseReader.ReadTrailer;
var
  Line: string;
  TrailerBytes: Integer;
begin
  TrailerBytes := 0;
  repeat
    Line := TakeText(PendingLength(LINE_END,
      FMaxHeaderBytes - TrailerBytes, TRUNCATED_CHUNKED_ERROR,
      Format('HTTP response trailer exceeds configured limit of %d bytes',
      [FMaxHeaderBytes])), Length(LINE_END));
    Inc(TrailerBytes, Length(Line) + Length(LINE_END));
    if (Line <> '') and not IsFieldLine(Line) then
      raise EHTTPError.Create(MALFORMED_CHUNKED_ERROR);
  until Line = '';
end;

procedure THTTPResponseReader.ReadBodyOfLength(const ALength: Integer);
begin
  while FBodyCount < ALength do
  begin
    if (FPendingCount = 0) and not Fill then
      raise EHTTPError.Create(
        'Invalid HTTP response: truncated fixed-length body');
    TakeBody(Min(FPendingCount, ALength - FBodyCount));
  end;
end;

procedure THTTPResponseReader.ReadBodyToEnd;
begin
  repeat
    TakeBody(FPendingCount);
  until not Fill;
end;

function THTTPResponseReader.Read(const AMethod: string;
  const ASkipRedirectBody: Boolean): THTTPResponse;
begin
  FResponse := Default(THTTPResponse);
  FBodyCount := 0;
  ReadHead;
  if (AMethod <> 'HEAD') and not HTTPStatusHasNoBody(FResponse.StatusCode) and
     not (ASkipRedirectBody and
       IsHTTPRedirectStatus(FResponse.StatusCode)) then
    ReadBody;
  SetLength(FResponse.Body, FBodyCount);
  Result := FResponse;
end;

end.

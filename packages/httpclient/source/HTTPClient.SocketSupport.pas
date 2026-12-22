unit HTTPClient.SocketSupport;

{ Socket writes and literal parsing shared by HTTP and TLS. An IP
  identity keeps its address family, even for IPv4 embedded in IPv6. }

{$I Shared.inc}

interface

uses
  {$IFDEF UNIX}
  Sockets;
  {$ELSE}
  WinSock2;
  {$ENDIF}

type
  THTTPIPv4Octets = array[0..3] of Byte;
  THTTPIPv6Octets = array[0..15] of Byte;

function TryParseIPv4(const AValue: string;
  out AOctets: THTTPIPv4Octets): Boolean;
function TryParseIPv6(const AValue: string;
  out AOctets: THTTPIPv6Octets): Boolean;

function SendSocketBytes(const ASocket: TSocket; const ABuffer: Pointer;
  const ALength: Integer): Integer; inline;

{$IFDEF UNIX}
{ One wait only. Callers recompute their own deadline after EINTR. }
function PollSocketOnce(const ASocket: TSocket; const ARead, AWrite: Boolean;
  const ATimeoutMilliseconds: Integer): Integer;
{$ENDIF}

const
  IPv4OctetCount = 4;
  IPv6GroupCount = 8;

implementation

uses
  {$IFDEF UNIX}
  BaseUnix,
  {$ENDIF}
  SysUtils;

{$IFDEF UNIX}
function PollSocketOnce(const ASocket: TSocket; const ARead, AWrite: Boolean;
  const ATimeoutMilliseconds: Integer): Integer;
var
  Descriptor: TPollFd;
begin
  Descriptor.fd := ASocket;
  Descriptor.events := 0;
  if ARead then Descriptor.events := POLLIN;
  if AWrite then Descriptor.events := Descriptor.events or POLLOUT;
  Descriptor.revents := 0;
  Result := fpPoll(@Descriptor, 1, ATimeoutMilliseconds);
  { POLLERR and POLLHUP let the caller read SO_ERROR, buffered bytes or EOF.
    POLLNVAL means the descriptor itself cannot be used. }
  if (Result > 0) and ((Descriptor.revents and POLLNVAL) <> 0) then
  begin
    fpSetErrno(ESysEBADF);
    Result := -1;
  end;
end;
{$ENDIF}

{ Suppress SIGPIPE on this send only. A caller can lend us the socket
  and still own both its options and the process signal disposition. }
function SendSocketBytes(const ASocket: TSocket; const ABuffer: Pointer;
  const ALength: Integer): Integer; inline;
{$IFDEF UNIX}
const
  {$IFDEF DARWIN}
  SendFlags = $80000; { MSG_NOSIGNAL in sys/socket.h, missing in FPC 3.2.2 }
  {$ELSE}
  SendFlags = {$IFDEF LINUX}MSG_NOSIGNAL{$ELSE}0{$ENDIF};
  {$ENDIF}
{$ENDIF}
begin
  {$IFDEF UNIX}
  Result := fpSend(ASocket, ABuffer, ALength, SendFlags);
  {$ELSE}
  Result := WinSock2.send(ASocket, ABuffer^, ALength, 0);
  {$ENDIF}
end;

{ Dotted-quad IPv4 text only. Deliberately strict: shortened forms ("127.1"),
  hexadecimal octets, octets with a leading zero ("010"), and bare integers
  are not canonical literals. HTTP classifies the resolver's binary answer.
  TLS rejects these spellings before the handshake. }
function TryParseIPv4(const AValue: string;
  out AOctets: THTTPIPv4Octets): Boolean;
var
  CharacterIndex, Part, Digits, Value: Integer;
  Current: Char;
begin
  Result := False;
  FillChar(AOctets, SizeOf(AOctets), 0);
  Part := 0;
  Value := 0;
  Digits := 0;
  for CharacterIndex := 1 to Length(AValue) do
  begin
    Current := AValue[CharacterIndex];
    if (Current >= '0') and (Current <= '9') then
    begin
      { A multi-digit octet may not start with 0: other parsers read it as
        octal, so it is not a canonical literal. }
      if (Digits = 1) and (Value = 0) then Exit;
      Inc(Digits);
      if Digits > 3 then Exit;
      Value := Value * 10 + (Ord(Current) - Ord('0'));
      if Value > 255 then Exit;
    end
    else if Current = '.' then
    begin
      if (Digits = 0) or (Part >= IPv4OctetCount - 1) then Exit;
      AOctets[Part] := Byte(Value);
      Inc(Part);
      Value := 0;
      Digits := 0;
    end
    else
      Exit;
  end;
  if (Digits = 0) or (Part <> IPv4OctetCount - 1) then Exit;
  AOctets[IPv4OctetCount - 1] := Byte(Value);
  Result := True;
end;

{ Parses colon-separated hexadecimal groups; the last group may be a dotted
  IPv4 tail when AAllowIPv4Tail, counting as two groups. }
function TryParseIPv6Groups(const AText: string;
  const AAllowIPv4Tail: Boolean; var AGroups: array of Word;
  out ACount: Integer): Boolean;
var
  Parts: TStringArray;
  PartIndex, CharacterIndex, Digit: Integer;
  Value: Cardinal;
  Tail: THTTPIPv4Octets;
begin
  Result := False;
  ACount := 0;
  if AText = '' then Exit(True);
  Parts := AText.Split([':']);
  for PartIndex := 0 to High(Parts) do
  begin
    if (PartIndex = High(Parts)) and AAllowIPv4Tail
       and (Pos('.', Parts[PartIndex]) > 0) then
    begin
      if (ACount + 2 > Length(AGroups))
         or not TryParseIPv4(Parts[PartIndex], Tail) then Exit;
      AGroups[ACount] := (Word(Tail[0]) shl 8) or Tail[1];
      AGroups[ACount + 1] := (Word(Tail[2]) shl 8) or Tail[3];
      Inc(ACount, 2);
      Continue;
    end;
    if (Length(Parts[PartIndex]) = 0) or (Length(Parts[PartIndex]) > 4)
       or (ACount >= Length(AGroups)) then Exit;
    Value := 0;
    for CharacterIndex := 1 to Length(Parts[PartIndex]) do
    begin
      case Parts[PartIndex][CharacterIndex] of
        '0'..'9': Digit := Ord(Parts[PartIndex][CharacterIndex]) - Ord('0');
        'a'..'f': Digit := Ord(Parts[PartIndex][CharacterIndex]) - Ord('a')
          + 10;
        'A'..'F': Digit := Ord(Parts[PartIndex][CharacterIndex]) - Ord('A')
          + 10;
      else
        Exit;
      end;
      Value := Value * 16 + Cardinal(Digit);
    end;
    AGroups[ACount] := Word(Value);
    Inc(ACount);
  end;
  Result := True;
end;

{ Parses every textual IPv6 form (compressed, uncompressed, mixed with a
  dotted IPv4 tail) into its 16 bytes. Zone identifiers are refused. }
function TryParseIPv6(const AValue: string;
  out AOctets: THTTPIPv6Octets): Boolean;
var
  Head, Tail: array[0..IPv6GroupCount - 1] of Word;
  Groups: array[0..IPv6GroupCount - 1] of Word;
  HeadCount, TailCount, GroupIndex, CompressAt: Integer;
  Text: string;
begin
  Result := False;
  FillChar(AOctets, SizeOf(AOctets), 0);
  Text := AValue;
  if (Length(Text) >= 2) and (Text[1] = '[')
     and (Text[Length(Text)] = ']') then
    Text := Copy(Text, 2, Length(Text) - 2);
  if (Text = '') or (Pos('%', Text) > 0) then Exit;
  FillChar(Groups, SizeOf(Groups), 0);
  CompressAt := Pos('::', Text);
  if CompressAt > 0 then
  begin
    if Pos('::', Copy(Text, CompressAt + 2, MaxInt)) > 0 then Exit;
    if not TryParseIPv6Groups(Copy(Text, 1, CompressAt - 1), False, Head,
       HeadCount) then Exit;
    if not TryParseIPv6Groups(Copy(Text, CompressAt + 2, MaxInt), True,
       Tail, TailCount) then Exit;
    if HeadCount + TailCount > IPv6GroupCount - 1 then Exit;
    for GroupIndex := 0 to HeadCount - 1 do
      Groups[GroupIndex] := Head[GroupIndex];
    for GroupIndex := 0 to TailCount - 1 do
      Groups[IPv6GroupCount - TailCount + GroupIndex] := Tail[GroupIndex];
  end
  else
  begin
    if not TryParseIPv6Groups(Text, True, Groups, HeadCount) then Exit;
    if HeadCount <> IPv6GroupCount then Exit;
  end;
  for GroupIndex := 0 to IPv6GroupCount - 1 do
  begin
    AOctets[GroupIndex * 2] := Byte(Groups[GroupIndex] shr 8);
    AOctets[GroupIndex * 2 + 1] := Byte(Groups[GroupIndex] and $FF);
  end;
  Result := True;
end;

end.

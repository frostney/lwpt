unit HTTPClient.Framing;

{ The lengths that HTTP messages declare. }

{$I Shared.inc}

interface

uses
  HTTPClient.Types;

{ Digits of ABase, 10 or 16, and nothing else. False for a number above
  High(Int64), too. }
function TryParseHTTPLength(const AText: string; const ABase: Integer;
  out ALength: Int64): Boolean;
{ What Content-Length says; False without one. Raises EHTTPError for a value
  that is no length, and for two that differ. }
function TryGetHTTPContentLength(const AHeaders: THTTPHeaders;
  out ALength: Int64): Boolean;

implementation

function TryParseHTTPLength(const AText: string; const ABase: Integer;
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

function TryGetHTTPContentLength(const AHeaders: THTTPHeaders;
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
      if not TryParseHTTPLength(Header.Value, 10, FieldLength) then
        raise EHTTPError.CreateFmt('Invalid HTTP Content-Length: %s',
          [Header.Value]);
      if Result and (FieldLength <> ALength) then
        raise EHTTPError.Create(
          'Invalid HTTP response: conflicting Content-Length headers');
      ALength := FieldLength;
      Result := True;
    end;
end;

end.

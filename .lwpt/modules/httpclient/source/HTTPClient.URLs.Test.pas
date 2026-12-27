{ HTTPClient.URLs.Test — how the package's own parser reads a URL and a
  redirect's target. What a request does with them is in
  HTTPClient.Requests.Test and HTTPClient.Test. }

program HTTPClient.URLs.Test;

{$I Shared.inc}

uses
  SysUtils,

  TestingPascalLibrary,

  HTTPClient.Types;

type
  THTTPURLTests = class(TTestSuite)
  private
    { Expects each left side to parse as the right one. }
    procedure ExpectParts(const APairs: array of string);
    procedure ExpectRefusals(const AURLs: array of string;
      const AError: string);
    procedure ExpectTargets(const APairs: array of string);
  public
    procedure SetupTests; override;
    procedure TestParts;
    procedure TestHostEnd;
    procedure TestUserInformation;
    procedure TestPort;
    procedure TestIPv6;
    procedure TestHostCharacters;
    procedure TestNormalReferences;
    procedure TestAbnormalReferences;
    procedure TestBaseHost;
  end;

{ 'scheme host port path', or the error. }
function Parts(const AURL: string): string;
var
  URL: THTTPParsedURL;
begin
  try
    URL := ParseHTTPURL(AURL);
    Result := URL.Scheme + ' ' + URL.Host + ' ' + IntToStr(URL.Port) + ' ' +
      URL.Path;
  except
    on E: EHTTPError do
      Result := E.Message;
  end;
end;

procedure THTTPURLTests.ExpectParts(const APairs: array of string);
var
  I: Integer;
begin
  for I := 0 to High(APairs) div 2 do
    Expect<string>(Parts(APairs[2 * I])).ToBe(APairs[2 * I + 1]);
end;

procedure THTTPURLTests.ExpectRefusals(const AURLs: array of string;
  const AError: string);
var
  URL: string;
begin
  for URL in AURLs do
    Expect<string>(URL + ' ' + Parts(URL)).ToBe(URL + ' ' + AError);
end;

procedure THTTPURLTests.ExpectTargets(const APairs: array of string);
const
  { RFC 3986 section 5.4. }
  BASE = 'http://a/b/c/d;p?q';
var
  I: Integer;
begin
  for I := 0 to High(APairs) div 2 do
    Expect<string>(THTTPURLParser.Resolve(BASE, APairs[2 * I]))
      .ToBe(APairs[2 * I + 1]);
end;

procedure THTTPURLTests.TestParts;
begin
  ExpectParts([
    'http://h.example', 'http h.example 80 /',
    'HTTPS://H.Example/a/b?c=/d', 'https H.Example 443 /a/b?c=/d',
    'http://127.0.0.1:8080/', 'http 127.0.0.1 8080 /',
    'http://h_1.example./x', 'http h_1.example. 80 /x']);
  ExpectRefusals(['h.example/x', '/x', ''], 'Invalid URL: missing scheme');
  ExpectRefusals(['ftp://h.example/x'], 'Unsupported scheme: ftp');
  ExpectRefusals(['http://', 'http:///x', 'http://:80/', 'http://user@/x'],
    'Invalid URL: empty host');
end;

procedure THTTPURLTests.TestHostEnd;
begin
  ExpectParts([
    'http://h.example?q=1', 'http h.example 80 /?q=1',
    'http://h.example?@other.example/', 'http h.example 80 /?@other.example/',
    'http://h.example#@other.example/', 'http h.example 80 /',
    'http://h.example:81#x', 'http h.example 81 /',
    'http://h.example/x?y#z?/@', 'http h.example 80 /x?y',
    { A space would end the request target. }
    'http://h.example/a b?c d', 'http h.example 80 /a%20b?c%20d',
    'http://h.example/ a  b ', 'http h.example 80 /%20a%20%20b%20',
    'http://h.example/' + string(WideString(WideChar($E9))) + ' ',
    'http h.example 80 /' + string(WideString(WideChar($E9))) + '%20']);
  ExpectRefusals(['http://h.example\@other.example/',
    'http://h.example\other.example/', 'http://h.example\'],
    'Invalid URL: backslash before the path');
end;

procedure THTTPURLTests.TestUserInformation;
begin
  ExpectParts([
    'http://user:secret@h.example/x', 'http h.example 80 /x',
    'http://first.example@h.example:81/', 'http h.example 81 /',
    'http://one@two@h.example/', 'http h.example 80 /',
    { Every character counts once, whatever it takes in UTF-8. }
    'http://us' + string(WideString(WideChar($E9))) + 'r@h.example/x',
    'http h.example 80 /x',
    'http://h.example/@x', 'http h.example 80 /@x']);
end;

procedure THTTPURLTests.TestPort;
begin
  ExpectParts([
    'http://h.example:/x', 'http h.example 80 /x',
    'https://h.example:00443/', 'https h.example 443 /',
    'https://h.example:65535/', 'https h.example 65535 /']);
  ExpectRefusals(['http://h.example:80x/', 'http://h.example:-1/',
    'http://h.example:+80/', 'http://h.example:$50/', 'http://h.example:0/',
    'http://h.example:65536/', 'http://h.example:4294967376/',
    'http://h.example:80:81/', 'http://h.example: 80/',
    'http://[::1]:x/'], 'Invalid URL: invalid port');
end;

procedure THTTPURLTests.TestIPv6;
begin
  ExpectParts([
    'http://[::1]/x', 'http ::1 80 /x',
    'http://user@[2001:db8::1]:81', 'http 2001:db8::1 81 /']);
  ExpectRefusals(['http://[::1/', 'http://[]/', 'http://[h.example]/',
    'http://[127.0.0.1]/', 'http://[[::1]]/', 'http://[fe80::1%25eth0]/'],
    'Invalid URL: invalid IPv6 address');
  ExpectRefusals(['http://[::1]h.example/', 'http://[::1]]/'],
    'Invalid URL: invalid host');
end;

procedure THTTPURLTests.TestHostCharacters;
begin
  ExpectRefusals(['http://h example/', 'http://h%2eexample/',
    'http://h'#$C3#$A9'.example/', 'http://h.example;x/', 'http://h[1]/'],
    'Invalid URL: invalid host');
  ExpectRefusals(['http://h'#0'.example/', 'http://h.example/a'#9'b',
    'http://h.example/a'#13#10'b', 'http://h.example/a'#127,
    #10'http://h.example/', 'http://h.example/#'#10],
    'HTTP request URL contains a control character');
end;

{ RFC 3986 section 5.4.1. }
procedure THTTPURLTests.TestNormalReferences;
begin
  ExpectTargets(['g:h', 'g:h', 'g', 'http://a/b/c/g', './g', 'http://a/b/c/g',
    'g/', 'http://a/b/c/g/', '/g', 'http://a/g', '//g', 'http://g',
    '?y', 'http://a/b/c/d;p?y', 'g?y', 'http://a/b/c/g?y',
    '#s', 'http://a/b/c/d;p?q#s', 'g#s', 'http://a/b/c/g#s',
    'g?y#s', 'http://a/b/c/g?y#s', ';x', 'http://a/b/c/;x',
    'g;x?y#s', 'http://a/b/c/g;x?y#s', '.', 'http://a/b/c/',
    './', 'http://a/b/c/', '..', 'http://a/b/', '../', 'http://a/b/',
    '../g', 'http://a/b/g', '../..', 'http://a/', '../../', 'http://a/',
    '../../g', 'http://a/g']);
  { An empty Location names no target. }
  ExpectTargets(['', '']);
end;

{ RFC 3986 section 5.4.2. }
procedure THTTPURLTests.TestAbnormalReferences;
begin
  ExpectTargets(['../../../g', 'http://a/g', '../../../../g', 'http://a/g',
    '/./g', 'http://a/g', '/../g', 'http://a/g', 'g.', 'http://a/b/c/g.',
    '.g', 'http://a/b/c/.g', 'g..', 'http://a/b/c/g..',
    '..g', 'http://a/b/c/..g', './../g', 'http://a/b/g',
    './g/.', 'http://a/b/c/g/', 'g/./h', 'http://a/b/c/g/h',
    'g/../h', 'http://a/b/c/h', 'g;x=1/./y', 'http://a/b/c/g;x=1/y',
    'g;x=1/../y', 'http://a/b/c/y', 'g?y/./x', 'http://a/b/c/g?y/./x',
    'g?y/../x', 'http://a/b/c/g?y/../x', 'g#s/../x', 'http://a/b/c/g#s/../x',
    'http:g', 'http:g', '/x?u=http://h.example/',
    'http://a/x?u=http://h.example/', '1:g', 'http://a/b/c/1:g']);
end;

procedure THTTPURLTests.TestBaseHost;
begin
  Expect<string>(THTTPURLParser.Resolve('https://user@[::1]:444', 'g'))
    .ToBe('https://[::1]:444/g');
  Expect<string>(THTTPURLParser.Resolve('https://h.example/a?b=c/d', 'g'))
    .ToBe('https://h.example/g');
  Expect<string>(THTTPURLParser.Resolve('https://h.example:443/a',
    '//other.example/x')).ToBe('https://other.example/x');
  Expect<string>(THTTPURLParser.Resolve('https://h.example/a',
    '//other.example:81/a/../b/./c?d/../e#f/../g'))
    .ToBe('https://other.example:81/b/c?d/../e#f/../g');
  Expect<string>(THTTPURLParser.Resolve('https://h.example/a',
    '//other.example?x')).ToBe('https://other.example?x');
end;

procedure THTTPURLTests.SetupTests;
begin
  Test('reads a URL''s parts', TestParts);
  Test('the host ends where the path, query or fragment begins',
    TestHostEnd);
  Test('the host follows the last @', TestUserInformation);
  Test('a port is a number that a port can be', TestPort);
  Test('brackets hold an IPv6 address', TestIPv6);
  Test('refuses hosts and text with more than one reading',
    TestHostCharacters);
  Test('resolves the RFC''s normal references', TestNormalReferences);
  Test('resolves the RFC''s abnormal references', TestAbnormalReferences);
  Test('a target keeps the host and port of its base', TestBaseHost);
end;

begin
  TestRunnerProgram.AddSuite(THTTPURLTests.Create('HTTPClient URLs'));
  TestRunnerProgram.Run;
  ExitCode := TestResultToExitCode;
end.

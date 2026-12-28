# Make HTTP requests with the `httpclient` package

The `httpclient` package makes HTTP and HTTPS requests from a FreePascal
program. It needs no library beside the program: TLS comes from the operating
system, which on Linux and the BSDs means an installed OpenSSL. `lwpt`
downloads dependencies and publishes packages with it. The
[consumer guide](consumer-guide.md) shows how to add the package to a
project.

This page describes `httpclient` 0.15.7. Version 0.13.0 added `ContentDecoder`,
and version 0.14.0 added `Connections`. Version 0.15.0 removed the unit
`StringBuffer`, which the client did not use. Version 0.15.1 compiles for
targets that are neither Unix nor Windows with `HTTPCLIENT_NO_SOCKETS`. Version
0.15.2 sends its own name as the default `User-Agent`, and version 0.15.3 is
stricter about redirects, header text and URLs. Since version 0.15.4 a build
with `HTTPCLIENT_NO_SOCKETS` refuses a host such as `a.invalid` with the same
error as other builds. Version 0.15.5 reads the system's certificates once with
OpenSSL, and version 0.15.6 compiles for FreeBSD, OpenBSD, NetBSD and DragonFly.
With Free Pascal 3.2.2 and 3.2.3 it can connect only on FreeBSD of these four:
for the others, their `Sockets` unit leaves the length byte out of a socket
address. Free Pascal 3.2.4 adds it for OpenBSD, where requests over IPv4 then
work. Version 0.15.7 changes only the package's tests and how it names a system
constant. OpenBSD's own TLS library, LibreSSL, lacks functions that some TLS
options need, so a request with its own trust anchors or client identity fails
there.

```pascal
program Fetch;

{$mode delphi} {$H+}

uses
  HTTPClient;

var
  Options: THTTPRequestOptions;
  Response: THTTPResponse;
begin
  Options := DefaultHTTPRequestOptions;
  Options.RequestTimeoutMilliseconds := 10 * 1000;
  Response := HTTPGet('https://example.com/', nil, Options);
  WriteLn(Response.StatusCode, ' ', Length(Response.Body), ' bytes');
end.
```

A request runs on the calling thread and returns once the response is whole.
Any status is a response. An `EHTTPError` means that there is none to use: none
arrived whole, its body could not be decoded, or the request's own options
refused it.

| Function | Sends |
| --- | --- |
| `HTTPGet`, `HTTPHead` | No body |
| `HTTPPost`, `HTTPPut`, `HTTPDelete` | A body with the content type you name |
| `HTTPRequest` | Any of `GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE` and `OPTIONS`, with its content type among the headers |

The client writes `Host` and `Content-Length` itself and leaves out yours, and any
`Transfer-Encoding`. Name your program in a `User-Agent` header: without one it
sends `lwpt-httpclient`. A request that opens a connection of its own, rather
than one from [`Connections`](#keep-connections-open), also sends
`Connection: close`. `Body` is a `TBytes`, so binary content arrives
unchanged. `Headers` holds the names in lower case.

A header name must be a token, and a value may hold no control character
except a tab. Otherwise the request fails before it connects.

## Redirects

By default a request follows up to 20 redirects.

- Once a redirect leaves the scheme, host and port of the first URL, the client
  no longer sends your `Authorization`, `Cookie` and `Proxy-Authorization`
  headers, even if a later redirect comes back. That includes a redirect from
  `http` to `https` and from `example.com` to `www.example.com`. Before 0.15.3
  they went along. Your TLS options are used only for the first URL's origin.
- Every other header still goes along. If one of them holds a secret, such as
  an API key, set `MaximumRedirects` to 0. If your program then follows a
  redirect itself, leave out its credentials for another origin.
- A 303 on any method but `GET` and `HEAD`, and a 301 or 302 on a `POST`,
  continues with a `GET` without the body and without the headers that describe
  it, such as `Content-Type`. Every other redirect sends the body again, also to
  another origin.
- A relative `Location` is resolved as RFC 3986 says: from `/a/b`, `c` leads to
  `/a/c` and `//other.example/x` to another host. Before 0.15.3 both were paths
  on the first host, `/c` and `//other.example/x`.
- A `Location` with a scheme other than `http` and `https`, such as
  `mailto:x`, raises `EHTTPError`.

## Options

Start from `DefaultHTTPRequestOptions`. A record you fill in yourself has no
limits set and is refused.

| Field | Default | Meaning |
| --- | --- | --- |
| `MaxResponseBodyBytes` | 64 MiB | A larger body raises `EHTTPResponseTooLarge`, before it is read when the server names its length. At most 2,147,483,647 |
| `MaxResponseHeaderBytes` | 64 KiB | For the response's head, interim responses included |
| `RequestTimeoutMilliseconds` | 120 s | For the whole request, redirects included. `HTTP_NO_TIMEOUT` sets none |
| `MaximumRedirects` | 20 | The redirect after that is the answer, or an error with `RedirectLimitIsError` |
| `RedirectMode` | `hrmFollow` | `hrmManual` returns a redirect; `hrmError` raises |
| `Destination` | Any host | See [limit where a request may go](#limit-where-a-request-may-go) |
| `HostCheck`, `MethodHostCheck` | None | A check of your own, see below |
| `ConnectAddress` | None | An IPv4 address to connect to first instead of looking the host up. Redirects look theirs up. Not allowed together with `papDeny` |
| `TLS` | System trust | Trust anchors and a client certificate ([ADR-0050](../adr/0050-outbound-tls-client-options.md)) |
| `URLParser` | The package's | See [use your own URL rules](#use-your-own-url-rules) |
| `ContentDecoder` | None | See [receive compressed bodies](#receive-compressed-bodies) |
| `Connections` | None | See [keep connections open](#keep-connections-open) |
| `Cancellation` | None | See [end a request early](#end-a-request-early) |
| `OnExchange` | None | See [see what a request did](#see-what-a-request-did) |

## Errors

| Class | Raised when |
| --- | --- |
| `EHTTPRequestTimeout` | The time limit passed |
| `EHTTPRequestCancelled` | The request was cancelled |
| `EHTTPResponseTooLarge` | The body is over the limit |
| `EHTTPTLSVerificationError` | The server's certificate was refused, so a retry cannot succeed |
| `EHTTPDestinationDenied` | Your own check refused the destination; `Scope` names it |
| `EHTTPError` | Everything else, and the base class of the above |

Tell errors apart by class. The texts can change.

## Limit where a request may go

`Destination` applies to the first request and to each redirect.

- `RequireHTTPS` refuses plain HTTP.
- `AllowedHosts` lists the only hosts it may contact. A refused host is not
  looked up.
- `PrivateAddressPolicy` set to `papDeny` connects only to globally reachable
  addresses. A name with both kinds of address is reached at a public one.

For any other rule, set `HostCheck`. It is asked once for the name, with an
empty address, and once for each address the name has. Return `False` to
refuse the host or leave the address out, and say why in `AReason`.
`MethodHostCheck` also gets the method, for a host that may be read but not
written to.

## End a request early

Create a `TNetworkCancellation` from `HTTPClient.Cancellation`, pass it in
`Cancellation`, and call `Cancel` from another thread. The request ends
within 50 ms, except while the system looks up a name. References are
counted: a thread that may outlive the creator calls `AddReference`, and each
holder calls `Release` once.

## See what a request did

`OnExchange` is called once for each hop, in order and on the thread that
makes the request. A `THTTPExchange` holds the headers as they were sent and
received, the sizes, the address connected to, whether an earlier request
opened the connection, and how long each step took. A step the hop did not
make is `HTTP_STEP_NOT_MADE`. A hop that failed says why
in `Error`.

## Receive compressed bodies

By default a request asks for no compression, and `Body` holds the bytes the
server sent. To have gzip, deflate and Brotli bodies asked for and decoded,
name the decoder:

```pascal
uses
  HTTPClient,
  HTTPClient.ContentCodings;

// ...
Options.ContentDecoder := THTTPContentCodings;
```

`MaxResponseBodyBytes` then limits the decoded body too. `Headers` still say
what was sent, `content-encoding` and `content-length` included. Brotli is
asked for over HTTPS only. A request with a `Range` header asks for the body
as it is. If you set `Accept-Encoding` yourself, the client leaves it alone and
still decodes what it can. A part of a compressed body cannot be decoded, so
leave the decoder out when you ask for one.

Naming the class links the decoders, about 160 KB. For another coding,
descend from `THTTPContentDecoder`.

## Keep connections open

By default each hop opens a connection and closes it. To let requests use the
connections of earlier ones, give them a pool:

```pascal
uses
  HTTPClient,
  HTTPClient.Connections;

// ...
Pool := THTTPConnectionPool.Create;
try
  Options.Connections := Pool;
  // Requests with these options, on any thread.
finally
  Pool.Free;
end;
```

Free the pool after its last request has returned. `Close` ends the idle
connections earlier and keeps no others.

With a pool and OpenSSL, requests also offer HTTP/2. Requests to one origin then
share a connection at the same time. On Windows and macOS, and for `http`
URLs, they use HTTP/1.1, where one request uses a connection at a time.

- A pool keeps up to 16 idle HTTP/1.1 connections and 16 idle HTTP/2
  connections. One that was idle for more than 60 seconds is not used again. It
  closes when the pool's next request starts, or with `Close`.
- HTTP/2 requests share a connection only when they have the same
  `MaxResponseHeaderBytes`. While the first one opens it, the others to that
  origin wait for it, within their own time limits.
- Your address checks and `Destination` apply to a kept connection too.
- Only `GET`, `HEAD` and `OPTIONS` use a kept HTTP/1.1 connection. If the server
  had closed it, the request is sent once more on a new one.
- A hop that connects to `ConnectAddress` or uses your `TLS` options opens its
  own connection.

Naming the class links the pool and HTTP/2, about 60 KB.

## Use your own URL rules

Descend from `THTTPURLParser` and override what differs, then name the class
in `URLParser`:

```pascal
type
  TMyURLParser = class(THTTPURLParser)
    class function Normalize(const AURL: string): string; override;
    class function Resolve(const ABaseURL,
      ALocation: string): string; override;
    class function Parse(const AURL: string): THTTPParsedURL; override;
  end;
```

`Normalize` gets the URL of the request, `Resolve` the value of a `Location`
header, and `Parse` returns the parts of what the other two returned. Raise
`EHTTPError` for a URL you refuse. Whatever the parser returns, the client
refuses a host or path with a space or control character, a host that is not in
ASCII, a scheme other than `http` and `https` in lower case, and a port outside
1 to 65535.

The package's own parser refuses a URL that another program could read
differently:

- a control character anywhere
- a host with characters other than letters, digits, `-`, `.`, `_` and `~`,
  which includes a percent-encoded one; write an internationalized host in its
  `xn--` form
- an invalid IPv6 address, or text between its closing bracket and the port
- a port that is not a number from 1 to 65535; without one, also after a colon,
  the scheme's own is used
- a backslash before the path

It sends a space in the path as `%20` and never sends the fragment.

## Trusted certificates with OpenSSL

On Linux and the BSDs a program reads the system's trusted certificates with its
first HTTPS connection, and later connections share them. It reads them again
when `SSL_CERT_FILE` or `SSL_CERT_DIR` changes, or when the certificate file or
directory in use is replaced. A connection with TLS options of its own shares nothing
with others and reads the system's certificates itself when it needs them.

## Build variants

| Define | Effect |
| --- | --- |
| `HTTPCLIENT_UNICODE_STRINGS` | `string` is `UnicodeString` in the package, for programs in `delphiunicode` mode. Header text holds one byte in each character |
| `HTTPCLIENT_NO_SOCKETS` | No socket or TLS unit is linked and every request fails, for targets without sockets, such as WASI. A host that needs no lookup to be refused, such as `a.invalid` or an address the policy denies, gets the error of other builds |

Define them for the whole program. A unit that only describes requests can
use `HTTPClient.Types`, which links neither.

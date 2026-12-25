# One HTTP client for LWPT and GocciaScript

## Executive Summary

- The `httpclient` package covers what LWPT's requests and GocciaScript's
  `fetch` need, so there is one client to maintain.
- `THTTPRequestOptions` selects everything a request can do. Its defaults
  are the limits and options the package had.
- A program that parses URLs its own way passes its parser to the package. The
  package names no GocciaScript unit.

## Status

Implemented in the [`httpclient` package](../../packages/httpclient/source/HTTPClient.pas)
for [#630](https://github.com/frostney/lwpt/issues/630). This refines the
address rule of [ADR-0048](./0048-git-host-fetch-trust.md): a request with an
address policy now also connects over IPv6. How to use the package is in the
[HTTP client guide](../user/http-client.md).

## Context

LWPT and GocciaScript each kept a client that grew from the same code. LWPT's
had the size limits, client certificates and the checks against the IANA
address registries. GocciaScript's had cancellation, IPv6, host checks of the
program's own and a record of each hop. A program that wanted both had to
combine them itself, and a change to one did not reach the other.

## Decision

### One set of options

Keep the package's functions and its options record, and add what was missing
to that record: a cancellation, the redirect mode, host checks, an exchange
event and a URL parser. A program that names none of them keeps the options
and limits it had. A second client class or a descendant for each program
would have split the behavior again.

### Leave parts out by naming a class

Where a feature brings a lot of code, the options take a class reference that
is nil by default. The linker leaves the feature out of a program that never
names the class. A compiler define would build the whole program one way, and
two consumers in one program could not differ.

`THTTPURLParserClass` works like this too. A program whose URLs follow
another standard names a descendant of `THTTPURLParser`, and the package asks
it to normalize, resolve and split URLs. That lets GocciaScript apply its URL
rules without a dependency from the package to GocciaScript.

Two defines remain, because they change what can be compiled at all:
`HTTPCLIENT_NO_SOCKETS` for a target without sockets, and
`HTTPCLIENT_UNICODE_STRINGS` for programs whose own strings are
`UnicodeString`.

### Content codings

`HTTPClient.ContentCodings` decodes gzip, deflate and Brotli bodies. LWPT does
not name it: its archives must arrive byte for byte as they are hashed.
Naming it adds about 160 KB to a stripped x86_64 Linux program, most of it
Brotli's dictionary. The decoders are the package's own Pascal. FPC has none for
Brotli, and its `zstream` reads not every form servers send. FPC's `zinflate`,
which LWPT's archive code uses, would serve gzip and deflate. But both formats
need the same prefix codes, window and bounds, so one base holds them: every
decoder ends at the same output limit, deadline and cancellation.

A decoded body counts against the same limit as one that came uncoded, so a
small response cannot fill the memory. The deadline and cancellation hold while
decoding.

### Connections kept open, and HTTP/2

`HTTPClient.Connections` has a pool that the program creates, names in the
options and frees. Without one, each hop opens a connection and closes it, as
LWPT's requests did. LWPT keeps that: its downloads go to a few hosts, one
request each, and a pool for the whole process would need an owner that ends
it. Naming the pool adds about 60 KB to a stripped x86_64 Linux program.
The TLS part of it, about 5 KB, is in every program.

HTTP/2 comes with the pool only. Its gain is that requests share a connection,
which takes one that outlives a request. It is offered where OpenSSL makes the
TLS connection. Secure Transport and SChannel would need more code to negotiate
it, and the same requests work over HTTP/1.1 there.

No thread belongs to a connection. Of the requests that wait on an HTTP/2
connection, one reads for all of them, so a program with one thread needs no
thread manager. A connection that was idle for 60 seconds therefore closes when
the pool's next request starts, not at that moment.

A request whose method can change something never takes an idle HTTP/1.1
connection, because the client cannot tell whether a server that closed it had
read the request. HTTP/2 servers say which requests they did not act on, so
any request may share such a connection.

### Sockets that never block

A blocking connect or read cannot be ended from another thread on every
platform. All sockets of the client are nonblocking, and each wait ends at
the deadline or, with a cancellation, looks at it every 50 ms. This needs no
thread for each address. Looking a name up is the exception: the system call
blocks, so a request notices its deadline or cancellation only after it.

### IPv6 beside IPv4

The client asks the system for every address of a name and tries them in that
order. An address that has not answered after 250 ms is joined by the next
one, of the other family where there is one, and the first to connect is used
([RFC 8305](https://www.rfc-editor.org/rfc/rfc8305)). Under an address policy
each address is classified by itself and only the permitted ones are
tried. A name with both a public and a private address is therefore reached
at the public one.

`localhost` and the names below it are the loopback addresses without a
lookup, and names below `invalid` have none
([RFC 6761](https://www.rfc-editor.org/rfc/rfc6761)).

### Types without sockets

The types, errors and options live in `HTTPClient.Types`, which uses no
socket unit. A program can describe a request in a unit that does not
link the client. `HTTPClient` passes the names on, so existing `uses` clauses
keep working.

## Consequences

GocciaScript can replace its own client with the package and a small unit
that translates its names. Its error texts differ, so it must recognize
errors by class.

A dependency host that has an IPv6 address may now be reached over IPv6.

The response reader follows [RFC 9112](https://www.rfc-editor.org/rfc/rfc9112)
more closely. These responses were accepted before and now raise an error:

- a chunked body without the empty line that ends it, or with other bytes than
  CRLF after a chunk;
- one with a malformed trailer field, or a trailer above the header limit;
- a body without a length whose connection fails instead of closing;
- status 101, because the client never asks to switch protocols.

A download from a server that breaks these rules fails until the server is
repaired. A header limit of 512 MiB or more is refused too.

A lookup that hangs holds the request until the system gives up. A thread for
each lookup would avoid that, but every program would then need a thread
manager.

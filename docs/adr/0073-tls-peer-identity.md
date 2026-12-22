# Verify TLS peers by DNS name or IP address

## Executive Summary

- A DNS connection uses the requested host name even if the caller pins the socket address.
- A connection by IP address omits the server name and checks the leaf certificate's IP entries.
- OpenSSL verifies the peer during the handshake on the default path as well as with explicit options.

## Status

Implemented in [TransportSecurity](../../packages/httpclient/source/TransportSecurity.pas)
for [#377](https://github.com/frostney/lwpt/issues/377). This amends
the host name and handshake rules in [ADR-0050](./0050-outbound-tls-client-options.md).
The trust modes, anchor selection and public API remain the same.

## Context

A server can have an IP address in its certificate without a DNS name.
Treating the address as a host name can reject that certificate or accept
a numeric DNS entry. It also sends an IP literal in the server name extension.

## Decision

### IP address verification

Pass the intended peer identity to `StartTransportSecurity` or
`StartBoundedTransportSecurity`. A DNS name is sent as the TLS server name
and verified as a name. A dotted IPv4 address or an IPv6 address, including
a bracketed IPv6 literal, sends no server name, as required by
[RFC 6066 section 3](https://www.rfc-editor.org/rfc/rfc6066#section-3).
A verified IP address must match an `iPAddress` subject alternative name
on the leaf certificate. A DNS entry with the same text cannot match.
The identity keeps its address family even when an IPv6 address embeds
IPv4. This rule does not add IPv6 dialing to the HTTP client.

For IPv4, use four decimal octets without leading zeroes. A resolver may
interpret shortened, zero-padded or hexadecimal parts as an address.
The TLS client rejects these spellings before the handshake when every
part is numeric. A name such as `0x7f.example` still uses DNS verification.

- OpenSSL uses `X509_VERIFY_PARAM_set1_ip` with the parsed bytes, including
  on 1.1. The client checks that setting a DNS server name succeeded.
- Secure Transport omits `SSLSetPeerDomainName` for an IP address and
  evaluates a separate SSL policy with the unbracketed address.
- SChannel gets no target name for an IP address. The client uses Crypt32
  to check the server chain and purpose, then compares the parsed address
  with the leaf's IP entries.

Skipping verification also skips the identity check. It never enables SNI
for an IP address.

### When verification runs

With no anchors and no insecure mode, the client uses system trust. This
also applies when the caller supplies only a client identity.

A verified OpenSSL client sets `SSL_VERIFY_PEER` on the context before
`SSL_new`, including when the caller supplies no options. A verification
failure aborts the handshake before the client sends its certificate or
application data. On Windows the check follows the SChannel handshake.
A server can receive the client certificate before the check fails.
The client withholds application data until verification succeeds.

## Consequences

A server reached by address needs that address in its certificate. To use
a DNS certificate while connecting to a specific address, keep the name
as the intended identity and pin the connection separately. The
[client tests](../../packages/httpclient/tests/e2e/TransportSecurityClientOptions.E2E.Test.pas)
exercise both address families, a different address and a numeric DNS entry.

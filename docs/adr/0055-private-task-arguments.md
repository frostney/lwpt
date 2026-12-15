# Keep task arguments out of manifest diagnostics

## Status

Implemented for project discovery. Amends the diagnostic rule in
[ADR-0012](0012-manifest-placeholder-interpolation.md).

## Context

A developer may list available builds, tests or tasks in a checkout before
running any of them. Loading the manifest interpolates task arguments even
for a listing. Quoting a malformed placeholder or an invalid bare TOML
token can expose the value of an argument in CI logs.

## Decision

For a malformed task argument, report the field, argument index and
placeholder position. For an unknown placeholder, also list the valid
names for that context. Leave the argument and the unknown name out of
the message. Other fields retain the unknown name.

The TOML parser can fail before it has identified the field. Report the
manifest path and a syntax hint for that failure. Keep the parser's
resource-limit errors, which describe the exceeded limit.

## Consequences

Developers can locate a placeholder in a task without copying its value
into diagnostic output. Syntax errors lose some detail until the parser
can supply a location independently of the original token. This decision
covers diagnostics at [manifest intake](../../source/LWPT.Manifest.pas).
Commands and scripts that run may still print their own arguments.

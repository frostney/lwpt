# Check an origin before activation and after restore

## Executive Summary

- Every new origin checkpoint must fit the metadata limits a client uses.
- After restoring a backup, run `lwpt registry verify --full --data-dir <dir>`.
  A success means the active proof and all referenced archives were readable.
- Keep ordinary origin verification available for checking the sequence and
  token metadata without reading every package archive.

## Status

Implemented as part of [#248](https://github.com/frostney/lwpt/issues/248).
The protocol, storage format and client limits remain unchanged.

## Context

A snapshot chain can fit the metadata budget on its own and exceed it once
a client adds discovery, capabilities, keys, signatures and rotation pages.
A server that advances to such a checkpoint can strand a new mirror. A
different failure happens on restore. A valid checkpoint and snapshot can
survive a copy that lost an archive.

## Decision

Before publishing the initial pointer, renewing a checkpoint, publishing a
version, changing its availability or rotating the signing key, run the
ordinary acquisition and proof verifier against local bytes. Start at the
original public key and an empty accepted state. Count the root key read
and use the larger publication-enabled capabilities response. Reuse the
HTTP serializers, 1 MiB control response limit, page limit and cursors.
The candidate checkpoint and signature come from memory. Read other
documents from the store without calling the listener. Recheck the active
head before accepting a change to the advertised URL, which appears in
discovery and rotation pages. The publication guard covers that check
and the configuration replacement. Writers check their cached URL under
the same guard and refuse to advance or renew a head after a move.

Verify at the signed publication time. An expired but intact backup may
need renewal before clients can use it. Existing reader freshness rules
still apply. On failure leave the active pointer unchanged. Staged content
is subject to normal recovery.

For a full origin check, use the same proof and stream each distinct
archive through the package verifier. Check both length and digest.
Reject conflicting signed sizes for the same digest. For
an initialized mirror, use its existing proof and archive checks. A mirror
without an accepted state cannot pass a full check. Both roles print
`archives_verified = true` only after successful verification in ordinary
output. Silent mode suppresses the status fields and progress. Use its
exit code to determine success.

## Consequences

The origin now performs work proportional to the retained proof when it
activates a head. Checking every archive at publication would add work
proportional to the entire collection on every write. Keep that cost in
the explicit restore command. A full check covers active references,
including yanked versions. It cannot establish whether a backup is the
latest copy, whether an external trust pin matches or whether a private
signing key or TLS identity can be used. Keep the operator checks in the
[restore guide](../user/registry-deployment.md#backup-and-restore).

## Verification

The store tests exercise publication and key rotation one document below
and exactly at the client limit. The renewal test varies the total by one
byte and checks an over-budget URL change leaves the configuration intact.
A restore test removes an archive and replaces it with different
bytes of the same length before restoring the correct bytes. The mirror
tests check an empty mirror and a previously synchronized one with the
origin offline.

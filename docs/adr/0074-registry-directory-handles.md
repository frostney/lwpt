# Publish registry files through verified directories

## Executive Summary

- An origin or mirror checks ownership and write access when it opens or
  initializes its store. A shared writable directory stops the operation.
- Stage and publish files through directory handles. Replacing a directory
  name with a link cannot redirect a write to that link's target.
- Keep one service account per store and protect its parent. These checks
  depend on a trusted account and a local file system.

## Status

Implemented for [#314](https://github.com/frostney/lwpt/issues/314) in
[registry writes](../../source/LWPT.Registry.Writes.pas) and exercised by
[the store tests](../../source/LWPT.Registry.Store.Test.pas).
This extends the [origin](./0043-self-hosted-registry-origin.md) and
[publication](./0049-registry-remote-publication.md) decisions. It replaces
the description of pathname writes under
[mirror trust boundaries](./0045-verified-registry-mirror.md#trust-boundaries).

## Context

A write used to check each path component, close the check and then ask the
operating system to resolve the same names again to create or rename a file.
A directory could change between those steps. For example, activation could
leave the old pointer in place and write a new pointer into another directory.
Checking the name one more time would still leave a gap.

## Decision

Check the data root and existing registry directories before initialization
or recovery. Check each directory again as it is opened for a write, including
new directories. The layout identifies the fixed directories. Audit dates and
lease directories need a bounded walk. Opening a store does not require a scan
of every immutable object to check directory access.

- On Unix, open each component relative to its parent without following
  links. Match the opened directory's device and inode to the inspected
  entry. Require the effective user to own registry directories. Reject
  group or other write bits, including permissions visible through the
  POSIX ACL mask. On macOS also reject write grants to other principals
  in the extended ACL.
- On Windows, open one component relative to a directory handle and reject
  reparse points. Check the owner against the process token's user or
  default owner. Reject a missing DACL and write grants outside that
  identity, owner rights, SYSTEM and local administrators. Keep registry
  directory handles open without delete sharing during the operation.
- Keep the staged file and its parent open. Publish an immutable file
  exclusively. Replace a mutable file atomically. Keep the mirror deadline
  check immediately before activation. A failed activation leaves the old
  pointer in place. The usual recovery rules cover unreferenced content.
- Use the same primitives for keys, sync attempts, tokens, audit records,
  incoming archives and the registry's own lease files. Other users of
  producer leases keep their existing storage policy. The initialization
  lock outside the data root still coordinates creation of the root itself.

## Consequences

Operators may need to correct ownership or remove shared write access on
existing deployments. LWPT refuses an unsafe directory without silently
changing its permissions. Follow the
[deployment instructions](../user/registry-deployment.md#directory-access).
The checks add filesystem operations along the affected paths. Rechecking
the base URL under the publication guard reads the configuration without
repeating the layout walk.

The on-disk format, HTTP API and signing rules stay the same. A process
with the service account's own authority can replace stored data. Protect
backups, the parent directory and the account as before.

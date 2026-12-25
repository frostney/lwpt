# Keep link files for postbuild hooks that ask

## Executive Summary

- A postbuild hook of one build entry can set `link-files = true`.
- LWPT then keeps the linker map and object files with the cached program and
  gives the hook both through environment variables.
- Entries that do not ask are compiled and stored as before.

## Status

Implemented in [`LWPT.LinkFiles`](../../source/LWPT.LinkFiles.pas) and the
[build command](../../source/LWPT.Command.Build.pas) for
[#599](https://github.com/frostney/lwpt/issues/599), and pinned by the
[hook tests](../../tests/integration/Hooks.Test.pas). This extends
[ADR-0011](./0011-build-lifecycle-hooks.md) and
[ADR-0076](./0076-hook-build-context.md). The current contract is in the
[build guide](../user/build-system.md#give-a-postbuild-hook-the-linker-map-and-object-files).

## Context

FPC cannot write a SafeSEH table for 32-bit Windows. A step after linking can,
from the linker map and the object files. After a compile both lie in the
session's private staging. A cache hit restored only the executable, so the
same hook failed or did something else on the second build. Projects had to
turn the cache off.

## Decision

Declare the need on the hook, with `link-files = true`. The hook is what needs
the files. An entry-level switch could be left behind when its hook goes, and a
manifest-wide one would make every entry pay.

Accept it only where one linked program exists, which is the postbuild hook of
an entry. Reject it elsewhere when the manifest loads, because the variables
would silently be empty.

Let the compiler driver say how to ask for a map. The manifest then needs no
matching `-Xm` flag. A driver without such an option fails the entry.

Store the executable, the map and the object files as one artifact set, in the
form [ADR-0041](./0041-verified-test-executable-cache.md) uses for
test programs. Taking the set right after the compile keeps later hook changes
out of it. Such an entry has its own cache key, since the two stored forms
cannot stand in for each other.

Rewrite the paths in a restored map. A map names each object file by the path
the linker read, inside the staging of the session that linked. The set
therefore records the staging and project directories it came from, and a
restore replaces both with its own. A map that still names the old session
afterwards, because the linker spelled its path another way, is not used and
the program is compiled again. The alternative was to tell hooks to match
files by name only. Every hook would then need code for a problem that exists
only on a cache hit.

## Consequences

An entry that asks compiles with a map, stores more and restores more. A
program with more than 1,021 object files still builds, but is not cached.
Changing `link-files` recompiles the entry once. The map keeps the paths of
object files outside the project, which LWPT does not copy.

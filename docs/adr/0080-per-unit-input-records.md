# Record what each compiled FPC unit reads

## Executive Summary

- Every stored unit lists the includes and resources that FPC read for it,
  each with its digest. A change to one recompiles only the units that list
  it.
- The program's own file is no input of any unit.
- Where the source trace is uncertain, one changed include still starts a new
  set, as before.

## Status

Implemented for [#593](https://github.com/frostney/lwpt/issues/593) and
[#596](https://github.com/frostney/lwpt/issues/596). This replaces two rules
of [ADR-0065](0065-private-fpc-unit-reuse.md): that a changed include starts a
new set, and that a set holds only units and their objects. The rest of that
decision stands.

## Context

ADR-0065 put the content of each file that is not a Pascal source into the
identity shared by the whole set. One edited include, or one edited `.dpr`
file, then recompiled every unit. A program that linked a resource stored no
units at all, because FPC reads its copy of the resource beside the compiled
unit. In [GocciaScript](https://github.com/frostney/GocciaScript), whose
program has more than 200 units, both applied to everyday edits.

## Decision

1. Take the includes and linked files of each unit from the dependency graph,
   nested includes too. Store them with the unit, with the digest of each file.
   A resource name is stored as written, and in lower and upper case up to the
   first file that exists, so a file that appears there counts as a change.
2. Restore a unit only when its list equals the one that the current program's
   graph gives for the same source. The comparison covers the names, so an
   include that now resolves to another file counts as a change. For a unit
   that the current program does not use, compare the digests with the files
   on disk.
3. Leave the names and contents of files that are not Pascal sources out of
   the shared identity. The inputs of a configured compiler command, declared
   resources and the options stay in it.
4. Do this only when the graph is certain: no source has a second name through
   a link, each search option and the comment mode are known, no configured
   command adds its own options, and no `-Fw` option names a feedback file.
   Otherwise the shared identity keeps every content.
5. Check the graph against FPC's own trace. FPC does not report which unit
   reads an include. An include that the graph lists for no unit is therefore
   recorded for the whole set, so a change to it voids the set. A compiled unit outside the graph prevents storing.
   An include that the graph lists for another unit only would go unnoticed. The
   graph follows every branch it cannot evaluate, so it lists too many readers
   rather than too few. No case where it misses one is known.
6. Store the resource copies and string tables (`.rsj`) that belong to a
   stored unit. Never store a unit that links an object, because FPC looks for
   the object relative to the source. An unrecognised file beside the units
   still prevents storing.

## Consequences

- An include that every unit reads still recompiles them all.
- FPC decides which callers of a recompiled unit compile again, as it does
  after a source edit.
- The complete executable is unaffected: its fingerprint covers every input,
  whichever unit reads it.
- Sets stored by an earlier version are not read again. They age out of the
  shared cache.

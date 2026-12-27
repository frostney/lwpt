# Downloaded packages stay inside their files

## Executive Summary

- The root project decides what LWPT reads from the machine. A downloaded
  package's local sources have to be directories that it contains, and its unit
  directories have to be below the project's modules directory.
- Every name that becomes a directory in `.lwpt` follows the package-name
  grammar, in every manifest and in the lockfile.
- The lockfile identifies a source that a downloaded package contains as
  `dependency|<container>|<path>`, and so it does for the `[workspaces]` of a
  local dependency. This form is the same on every machine and in every kind of
  install.

## Status

Implemented in the [resolver](../../source/LWPT.Install.pas) for
[#700](https://github.com/frostney/lwpt/issues/700) and pinned by the
[boundary tests](../../tests/integration/PackageBoundaries.Test.pas). It
refines [ADR-0090](./0090-unknown-manifest-keys-are-errors.md): the keys of
`[dependencies]` and `[dev-dependencies]` stay free to choose, within the
grammar below. Registry packages keep the narrower grammar of
[ADR-0051](./0051-registry-dependency-sources.md), decision 6.

## Context

A dependency's manifest is written by someone else, and LWPT acts on it before
anyone has read it. Its names became directories that an install replaces, its
local sources were copied into `.lwpt/modules`, which projects commit, and its
unit directories became compiler options. None of them was limited to the
package.

A package can also contain others, which it names through `[workspaces]` or as
`./parts/inner`. The lockfile recorded the directory such a package was read
from. A resolution reads it from a scratch directory with a random name, so the
next frozen or offline install refused the lockfile.

## Decision

Every dependency key, every `[package].name` of a workspace and every lock entry
consists of letters, digits, `-` and `_` (`ValidPackageName`), in either case.
`lwpt add` already asked for that. Now every reader does.

The root project is trusted, and so is a package that is local to it, however
many local steps away. Their local sources may be any directory. Every other
package is downloaded, and so is all that it contains. Its local sources have
to be directories in its own files, after links are followed. A path that leaves
them is refused even when it would come back, because it then names a directory
that the project chose.

Its unit directories have to stay below the modules directory in the same way.
They may be in another package, since everything there is already available to
the project's compiler, and packages of one download name each other's
directories. What the compiler would make of the option line is checked for
every dependency, local ones included: no environment variable, and no space or
comma around a part of the path.

A source that a downloaded package contains gets the identity
`dependency|<container>|<path>`. So does a package from the `[workspaces]` of a
local dependency, because it is read from that dependency's installed copy.

- `<container>` is the package that brings the files into the project, in lower
  case. For a package inside a contained package it is still the outermost one.
- `<path>` leads from the root of that package to the directory, with `/`. Each
  part is spelled as the directory is named, so that a path which only macOS and
  Windows would find is refused there too. It holds no `|` and no control
  character.

`include` and `exclude` follow as `|include=…` and `|exclude=…`, as for every
other source, since they select different files. Within a downloaded package,
one directory with one selection therefore has one identity, whichever manifest
names it and in whichever way.

A path that the root project or a package local to it writes itself keeps the
form `local|<path>` and is still resolved from the project's root. So do the
`[workspaces]` of the project and of its members. A local
dependency that names one of its own packages both through `[workspaces]` and by
a path thus still gives two sources, which the resolver reports as a conflict.

The form can stay as it is after 1.0 because each part is fixed by something
that does not change between installs. The name is unique in the resolved graph
and has its own lock entry. That entry pins the files by hash, so the path
leads to the same content. Neither part depends on the machine, the project's
directory, the scratch directory or the order of resolution. The container's
version is left out, since its own entry records it.

## Alternatives

- **Refuse local sources in downloaded packages.** Packages that contain others
  are in use, and each contained directory is covered by the archive's hash.
- **Limit unit directories to the package itself.** This broke members of one
  download that name each other's directories.
- **Identify a source by the manifest that declares it.** The same directory
  would get two identities when two manifests name it, and the resolver would
  report a conflict.
- **Record the path below `.lwpt/modules`.** It would tie the lockfile to the
  layout of the store.

## Consequences

A dependency whose name does not follow the grammar has to be renamed. A
downloaded package that used files outside itself no longer installs. A
dependency, local or not, whose unit directory holds a `$` other than in one of
the compiler's own macros, or a space or comma around a part of its path, has to
change that entry. A lockfile that recorded a scratch directory is corrected by
the next plain install.

`lwpt registry publish` checks the names in the package's own manifest and in
those of its direct `[workspaces]` members. It does not look into the members'
own workspaces, for two members of one name or at unit directories. An install
still refuses those.

If a dependency is renamed in the project, the identities of the packages it
contains change with it.

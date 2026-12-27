# Downloaded packages stay inside their files

## Executive Summary

- The root project decides what LWPT reads from the machine. A downloaded
  package may only use directories that it contains.
- Every name that becomes a directory in `.lwpt` follows the package-name
  grammar, in every manifest and in the lockfile.
- The lockfile identifies a package that another one contains as
  `dependency|<container>|<path>`. This form is the same on every machine and
  in every kind of install.

## Status

Implemented in the [resolver](../../source/LWPT.Install.pas) for
[#700](https://github.com/frostney/lwpt/issues/700) and pinned by the
[boundary tests](../../tests/integration/PackageBoundaries.Test.pas). It
refines [ADR-0051](./0051-registry-dependency-sources.md), whose decision 6
sets the package-name grammar, and
[ADR-0090](./0090-unknown-manifest-keys-are-errors.md): the keys of
`[dependencies]` and `[dev-dependencies]` stay free to choose, within that
grammar.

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

The root project is trusted, and so is a package that is local to it, however
many local steps away. Their local sources may be any directory. Every other
package is downloaded, and so is all that it contains. Its local sources have
to be directories in its own files, after links are followed. Its unit
directories have to stay below the modules directory, because everything there
is already compiled into the project, and packages of one download may name
each other's directories.

A contained source gets the identity `dependency|<container>|<path>`:

- `<container>` is the package that brings the files into the project, in lower
  case. For a package inside a contained package it is still the outermost one.
- `<path>` leads from the root of that package to the directory, with `/`.

One directory therefore has one identity, whichever manifest names it and in
whichever way. The sources of the root project and of its workspaces keep the
form `local|<path>/`.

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
lockfile that recorded a scratch directory is corrected by the next plain
install.

If a dependency is renamed in the project, the identities of the packages it
contains change with it.

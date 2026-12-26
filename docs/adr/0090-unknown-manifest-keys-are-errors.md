# Unknown manifest keys are errors

## Executive Summary

- An unknown key in a known table of the root manifest is an error. The message
  names the table and the key and lists the known keys.
- In the manifest of a dependency an unknown key stays ignored, except for the
  source fields that LWPT refuses everywhere.
- An unknown top-level section keeps its warning.

## Status

Implemented in the [manifest schema](../../source/LWPT.Manifest.Schema.pas) for
[#677](https://github.com/frostney/lwpt/issues/677) and pinned by its
[tests](../../source/LWPT.Manifest.Schema.Test.pas). It extends the rule that
[ADR-0051](./0051-registry-dependency-sources.md) set for registries.

## Context

Most tables ignored a key that LWPT does not know, without a message. A
misspelled key then turned off what it was meant to set: `[test] include` ran
every test and said nothing. `[lint]`, `[health]`, registries, hooks and build
targets already refused such a key.

A dependency is different. Its manifest can be written for a newer version with
keys that an older one does not know, and the project that uses it cannot
change it.

## Decision

Apply one rule to every known table: refuse an unknown key in the root manifest
and ignore it elsewhere. This also makes `[health]` and `[duplication]` in a
dependency tolerant. The earlier error for `repo`, `ref`, `tag`, `asset`,
`path` and `subdir` in a dependency entry stays as it is in every manifest,
because LWPT would otherwise fetch something else. A workspace is checked when a command reads it as a
project of its own.

Tables such as `[dependencies]` and `[build]`, whose keys are names that the
project chooses, accept any name. An unknown section still gets the warning of
[ADR-0013](./0013-run-subcommand-and-build-rename.md).

## Alternatives

- **Warn.** A warning is easy to miss in CI output, and the command would go on
  without the setting.
- **Refuse the key in dependencies too.** Every new key would then break
  projects that use an older version.

## Consequences

A manifest with an unknown key stops loading until the key is corrected or
removed, so the change is made before 1.0 fixes the manifest format.

# Development dependencies belong to the current project

## Executive Summary

- Put author tools in `[dev-dependencies]` so library consumers skip them.
- Install regular and development dependencies for the root and each selected
  workspace member, even when a file filter omits the member manifest.
- Resolve one graph and keep the v4 lock and the existing compiler configuration.
- Move editable declarations with `add --dev` or `add` and verify the result
  with `install --frozen`.

## Status

Implemented for [#287](https://github.com/frostney/lwpt/issues/287). Extends
[ADR-0019](0019-add-remove-subcommands.md) and
[ADR-0039](0039-outdated-update-subcommands.md).

## Context

Two libraries may use incompatible versions of the same testing package.
When a project consumes either library, only dependencies needed by its
distributed code belong in the consuming project's graph. Within one
project FPC still sees a single unit namespace.

## Decision

- Both dependency sections accept the same sources, constraints and file
  filters. Reject names that collide across sections, including differences
  in case, while reading the manifest. Record the section on each authored
  declaration. Workspace discovery can also add an implicit dependency.
- Follow both sections of the project root and each workspace it discovers.
  Identify a member by its selected local source as well as its name. A
  same-named package from another directory cannot make itself a member.
  An explicit local or `workspace:` reference to a real member keeps
  membership.
- Follow regular dependencies of every other package, including tools.
  When a project imports a library as an ordinary dependency it leaves
  that library's development declarations behind. The same rule applies
  during online resolution, frozen verification and offline restore.
  Registry package edges still come from verified records. A registry
  archive's manifest supplies unit paths.
- Use the existing single-version graph, conflict diagnostics, v4 lock,
  committed modules and archives, and generated compiler configuration.
  A clean clone can build with `fpc @lwpt.cfg`. The manifest alone records
  the role. Every project command sees the complete local environment.
- A version requirement selects a tag even when a branch names the same
  commit. A different literal name can share that selection when the lock
  records the commit and the complete graph's matching constraint digest.
  Without this evidence, locked installs require the literal name itself.
- Plain installs recheck the root manifest under the install lock before
  staging. Frozen verification also checks the declarations of selected
  members, including manifests omitted from the installed file set.
- `add --dev` selects the development section. Plain `add` selects the
  regular section. Moving an editable dependency and changing its source
  use one manifest mutation transaction. Reject changes the editor cannot
  make without losing authored fields or comments. Reparse edits before
  the install transaction. Check the authored bytes again immediately before
  replacement. Rollback and recovery restore the original only while the
  current file matches the proposed publication. The install lock coordinates
  toolkit processes. Editors do not participate in the lock, so a save can
  still race the last check and filesystem replacement. `remove` handles
  either section and prunes packages that become unreachable.
- `outdated` and `update` inspect eligible direct declarations from both
  sections of the current manifest. Keep the existing comparison output
  and section when updating. An umbrella command never rewrites workspace
  manifests. A named comparison queries only the requested dependencies.
  The install still has to resolve the entire project.

## Consequences

Projects that already declare test packages as regular dependencies keep
their current behavior until an author moves a declaration. Upgrade the
CLI in every environment first. An older CLI can silently ignore a new
section and still verify a lock it wrote itself. Pin the CLI independently
of the testing library. Test an author checkout and a separate consumer
before publishing the library. Verify test execution and inventory
registration separately when a project relies on an older test runner.

For recovery, restore the manifest, lock, compiler configuration and
committed dependency state from the same revision. See the
[consumer guide](../user/consumer-guide.md#choose-who-needs-a-package)
for examples.

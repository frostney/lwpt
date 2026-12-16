# Publish one documentation tree on GitHub Pages

## Executive Summary

- [The website](https://frostney.github.io/lwpt/) renders the Markdown that contributors already maintain.
- Each pull request checks links. Site changes also build the static export.
- The site follows `main`. Installed help and release notes describe a particular version.

## Status

Implemented for [#90](https://github.com/frostney/lwpt/issues/90).

## Context

A visitor needs an installation path and a working example before exploring
the compiler, package model or architecture decisions. Keeping a second set
of guides for the web would let the two versions disagree. The toolkit
and a project built from its committed state must remain independent of
the website and its toolchain.

## Decision

- Use Fumadocs with the Next.js static export under `/lwpt`. Keep the
  landing page, navigation, local search index and build tooling under
  `website/`. Node is only a contributor and CI dependency.
- Render the tracked Markdown under `docs/`, including these decisions.
  Exclude `docs/spikes/`. Link to repository files outside the rendered
  set on GitHub. Keep the original Markdown usable there. Old pointers
  remain browsable but stay out of search.
- Read the command overview from the README. Generate the architecture
  index from the decisions. Sanitize the rendered HTML and check local
  paths, headings and the exported site before deployment.
- Build the site on pull requests that change its inputs. Only the
  deployment job on `main` may publish an artifact to GitHub Pages.
  No server, analytics script or external search service is required.

## Consequences

A broken internal link can fail the documentation check. Fix that link
where it is authored. A search uses the index downloaded by the reader's
browser. A reader offline with a checkout can still open the Markdown.

For the toolchain and local checks, see [Tooling](../contributor/tooling.md#documentation-site).
To revert a published change, revert the source change through the usual
pull request workflow and let the site deploy again.

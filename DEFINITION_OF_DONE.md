# Definition of Done

A change is done only when every applicable requirement below is satisfied. A
requirement may be marked not applicable only with a recorded reason.

## Implementation

- The implementation matches its investigated issue or user-confirmed
  mini-spec, including non-goals and failure behavior.
- The change follows [`AGENTS.md`](./AGENTS.md), [`VISION.md`](./VISION.md),
  package ownership, atomic-write rules, and existing public contracts.
- The solution is the smallest complete change and introduces no unrelated
  refactoring or external runtime dependency.
- New terminology and architectural boundaries are reflected consistently in
  code, tests, help text, and documentation.
- An ADR is added in the implementation PR only when the implementation makes
  or reverses an architectural decision. Planned features do not receive ADRs.

## Tests and verification

- Focused tests covering the changed behavior pass, including negative and
  recovery paths where applicable.
- Required CI and review evidence belongs to the exact final head. A new head invalidates earlier evidence.
- Review completion includes the independent review that
  [`ORCHESTRATION.md`](./ORCHESTRATION.md) requires for the exact final head,
  with its report recorded on the PR, and zero unresolved threads. Every
  review thread, including resolved ones, has a reply with an evidence-backed
  disposition.
- Each delivery or review requirement marked not applicable has an
  explicit evidence-backed reason.
- FreePascal behavior relied upon by the change is checked against the live
  compiler rather than memory.
- No test is silently skipped, disabled, focused, or weakened to obtain a
  passing result.
- A change that edits any workspace package under `packages/` refreshes its
  committed snapshot in the same PR: run `./build/lwpt install` and commit the
  updated `.lwpt/modules/<name>/` and `lwpt.lock`. `install --frozen`
  re-derives each workspace module from its `packages/<name>/` source and
  fails, naming the package, when the source no longer matches the locked
  `computedHash`. That runs locally as the first gate command below and in
  CI, where `ci.yml` also fails if the plain `lwpt install` that follows
  changes any committed toolkit state.
- The universal project gate passes from the repository root:

  ```sh
  ./build/lwpt install --frozen
  ./build/lwpt format --check
  ./build/lwpt build --clean
  ./build/lwpt agents --check
  ./build/lwpt test
  ```

- E2E coverage is required for changes affecting networking, installation,
  CLI subprocess behavior, platform integration, or release behavior.
- Release preparation reuses a successful exact-main integrated CI run for the
  unchanged ordinary and E2E project routes. It does not repeat those complete routes
  locally merely to restate the same proof. Approved source fixes run their
  affected focused suites before the preparation PR; that PR's required CI and
  the resulting integrated-main CI become the final full-suite evidence.
- Every change merges only after `ci.yml`'s `delivery-admission` check, which
  covers the full six-target matrix, passes on its exact head, and not while a
  failed push run of `ci.yml` on `main` is unfixed, as
  [`ORCHESTRATION.md`](./ORCHESTRATION.md) describes. During remediation, use an
  allow-listed diagnostic slice; a diagnostic is never merge evidence.
- An intermittent-failure fix names the pinned mechanism and its evidence;
  timeout bumps, retries, and quarantines are mitigations and link a
  tracking issue instead.

## Documentation and decisions

- User-facing documentation, examples, command help, and configuration
  references describe the implemented behavior.
- Documentation does not present planned work as shipped behavior.
- Links and examples affected by the change have been checked.
- Any implementation ADR explains the decision actually made and links to the
  implementation context; it is not a speculative feature specification.

## Review and handoff

- The diff has been self-reviewed for correctness, scope, security, failure
  handling, concurrency hazards, and accidental generated-file edits.
- An independent review has been performed where the workflow requires it.
- The draft pull request is focused and reports the validation commands and
  results.
- Required CI checks pass before merge, and deferred follow-up work is explicit
  rather than hidden in the implementation.

## Live verifier

The live verifier exercises LWPT as its user would—through the built `lwpt`
CLI, the registry container, or the deployed documentation site—before handoff
and, for a `merged` delivery, again on the delivered result after the merge.

### Before handoff

- **CLI, runtime, packaging, and registry changes**: Pass the universal project
  gate above, exercise the changed CLI flow through `./build/lwpt` against a
  real project or temporary workspace, and confirm `.github/workflows/ci.yml`'s
  `delivery-admission` check (six-target build/test, E2E, and
  `registry-container`) passes on the exact final PR head.
- **Documentation site changes** (`website/**`, `docs/**`, `README.md`,
  `source/LWPT.Core.pas`, `.github/workflows/pages.yml`): Confirm
  `.github/workflows/pages.yml` passes (`npm test` and `npm run build` static
  export); for layout or UI changes, inspect the rendered page locally before
  handoff.

### After merge (`merged` delivery)

- **CI on `main`**: Confirm `.github/workflows/ci.yml` (`delivery-admission`)
  passes on the merge commit on `main`.
- **Documentation site**: For changes matching `.github/workflows/pages.yml`'s
  `push` paths (`website/**`, `docs/**`, `README.md`, `source/LWPT.Core.pas`,
  `.github/workflows/pages.yml`), wait for `pages.yml`'s `deploy` job to
  finish on `main`, then open the changed page(s) on
  `https://frostney.github.io/lwpt/` and confirm the updated content is live
  and renders cleanly.
- **Governance- or CI-only changes outside `pages.yml`'s `push` paths**:
  Confirm the merged files and passing `ci.yml` on `main`.
- Release archive and registry container smoke checks
  (`.github/workflows/release.yml`'s `install-smoke` and
  `registry-container-smoke`) run on tagged releases under
  [Release readiness](#release-readiness), separate from ordinary `merged`
  deliveries.

## Release readiness

A release is not ready until LWPT's project-local architecture drift check has
compared source, tests, manifests, workflows, documentation, ADRs, and domain
context. Every finding must be fixed or explicitly waived with a rationale.
This check belongs in LWPT's `/prepare-release` workflow and is not a customer
feature or a consumer-project responsibility.

Release preparation runs the release-specific local evidence that integrated
CI does not provide: frozen and generated-state verification, version
agreement, format and agent-reference checks, a release-mode build, Markdown
lint, architecture drift, and changelog preview. A complete local ordinary/E2E
rerun does not substitute for absent or stale exact-main integrated evidence;
that state blocks preparation. After preparation changes, rerun only affected
focused suites locally and let the preparation PR plus integrated-main CI
provide the complete matrix.

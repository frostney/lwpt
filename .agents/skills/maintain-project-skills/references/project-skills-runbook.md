# Project Agent Skills maintenance runbook

Use this runbook for project-scoped installations of the reusable Known Good
Route Agent Skills update workflow. The scheduled runtime remains in KGR; the
consumer owns only its thin caller and generated project inventory.

## Add or upgrade a caller

- Confirm the inventory root from the repository, not from a remembered layout.
  The root is `.` for an ordinary project and may be a nested project such as
  `paddy` in a monorepo.
- Put the caller at the consumer repository root as
  `.github/workflows/update-project-skills.yml`. A nested skills root changes an
  input, not the location of the caller workflow.
- Keep only `schedule`, `workflow_dispatch`, maximum caller permissions, and one
  reusable-workflow job in the consumer. Do not copy the refresh/publish jobs or
  introduce another updater action.
- Grant `actions: read`, `contents: write`, `issues: write`, and
  `pull-requests: write` in the caller. GitHub prevents a called workflow from
  gaining permissions absent from its caller, and a caller that grants fewer
  makes the run fail at startup. The reusable workflow narrows each job to what
  it needs: the refresh job gets `contents: read`; the publish job gets the
  artifact read and repository write capabilities (`actions: read`,
  `contents: write`, `pull-requests: write`); the report job gets
  `issues: write` for the blocked-refresh issue and `pull-requests: read`
  to check for a previous draft when there is nothing to publish.
- Pass a GitHub App's ID as `app-id` and its private key as the
  `app-private-key` secret, so the publish job pushes and opens the pull
  request as the App and its `pull_request` runs start at once. Install the
  App on the repository with **Contents** and **Pull requests** set to read
  and write; the job asks for no more. Without them the workflow's own token
  publishes, and GitHub holds the pull request's runs with `action_required`
  until someone approves them: **Approve workflows to run** in the merge box,
  or `gh api -X POST repos/<owner>/<repo>/actions/runs/<run id>/approve` (list
  the held runs with `gh run list --branch <pr-branch> --json databaseId,event,conclusion`).
  Starting CI with `workflow_dispatch` does not replace that: GitHub shows the
  dispatched run's checks on the head commit, but does not evaluate them for
  the pull request, so they do not satisfy a required status check.
- Pin the reusable workflow by its full 40-character SHA. When upgrading, read
  the KGR diff between the old and proposed pins, verify the new revision is on
  the default branch, and change only the pin and inputs justified by that diff.
  A draft-PR head is not a durable pin because a squash merge replaces it.
- Preserve the caller's chosen schedule, manual trigger, branch, title, body,
  nested root, repair policy, and normalization policy unless the request
  explicitly changes them.

Use this complete root-inventory caller as the authoring shape:

```yaml
name: Update project Agent Skills

on:
  schedule:
    - cron: "17 6 * * 1"
  workflow_dispatch:

permissions:
  actions: read
  contents: write
  issues: write
  pull-requests: write

jobs:
  update:
    uses: frostney/known-good-route/.github/workflows/update-project-skills.yml@0123456789abcdef0123456789abcdef01234567
    with:
      skills-root: "."
      skills-cli-version: "1.5.23"
      pr-branch: "automation/update-agent-skills"
      app-id: ${{ vars.SKILLS_APP_ID }}
    secrets:
      app-private-key: ${{ secrets.SKILLS_APP_PRIVATE_KEY }}
```

Replace the placeholder with the merged KGR revision's full 40-character SHA.
The variable and secret names are the caller's own; any names work as long as
both values reach the reusable workflow.
For a nested Paddy inventory, keep the caller at the same root path and replace
only the relevant `with` block:

```yaml
    with:
      skills-root: "paddy"
      skills-cli-version: "1.5.23"
      repair-find-skills: true
      normalize-lock-hashes: true
      pr-branch: "automation/update-paddy-agent-skills"
      pr-title: "chore(paddy): refresh project Agent Skills"
      app-id: ${{ vars.SKILLS_APP_ID }}
```

To fail a consumer's CI when its `AGENTS.md` skills block no longer matches
the installed skills, add a job that calls the read-only check at the same
pinned revision:

```yaml
jobs:
  agents-block:
    permissions:
      contents: read
    uses: frostney/known-good-route/.github/workflows/verify-agents-block.yml@0123456789abcdef0123456789abcdef01234567
    with:
      skills-root: "."
```

## Inputs

| Input | Default | Contract |
| --- | --- | --- |
| `skills-root` | `.` | Relative project root containing `.agents/skills`, `skills-lock.json`, and the `AGENTS.md` that holds the skills block. |
| `skills-cli-version` | `1.5.23` | Exact CLI version; validate lockfile behavior before upgrading. |
| `repair-find-skills` | `false` | Full-depth repair only when the sole deletion warning names an existing `find-skills`. |
| `normalize-lock-hashes` | `false` | Recompute `computedHash` from canonical folders before and after refresh, using the CLI's algorithm. |
| `pr-branch` | `automation/update-agent-skills` | Branch dedicated to generated skill changes. |
| `pr-title` | `chore(skills): refresh project Agent Skills` | Commit and draft PR title. |
| `pr-body` | generated ownership summary | Draft PR body. |
| `app-id` | `""` | Client ID or numeric App ID of the GitHub App that publishes; give it with the `app-private-key` secret, or neither. |

The one secret, `app-private-key`, is that App's private key. Only the publish
job receives it.

Treat hash normalization as opt-in maintenance for known stale CLI hashes, not
as a general repair for manually edited inventory. A fresh `find-skills` install
with CLI 1.5.23 still requires this opt-in to reconcile its recorded hash with
the canonical folder. Other deletions, renames,
source identity changes, and incomplete upstream checks stop the workflow.

## Migrate a deleted or renamed skill

An automated deletion warning is a stop, not permission to discard a skill.

1. Read the lock entry to identify the exact source and recorded `skillPath`.
2. Inspect the source repository's current tree and history. Establish whether
   the skill was deleted, renamed, moved, folded into another skill, or only
   hidden by discovery depth.
3. Compare the old entrypoint and candidate replacement. Record evidence that
   the replacement preserves the project's intended capability; do not infer a
   migration from similar names alone.
4. From the validated project root, use the caller's pinned skills CLI to remove
   the old project skill and add the selected replacement. Use `--full-depth`
   only when the source layout requires it. Never add `-g`.
5. Validate the complete lock-to-directory inventory and review the generated
   diff. Keep unrelated skills and generated supporting files intact.

The reusable `find-skills` repair input is the only scheduled exception. It is
appropriate only for an existing `find-skills` entry that the CLI alone reports
as deleted; it does not authorize adding that skill to a project that did not
already select it.

## Diagnose a failed run

- Inventory or hash failure: compare `skills-lock.json` with canonical
  `.agents/skills/<name>` folders. A locked skill without its folder fails; a
  folder without a lock entry is project-authored and passes. Reproduce with
  the pinned CLI at the exact project root. Do not patch `SKILL.md` or hashes
  manually.
- Deleted or renamed upstream entry: follow the source-evidence migration above.
- Changes outside generated scope: inspect the CLI's output and caller root.
  The workflow intentionally rejects package locks, helper copies, and other
  collateral files. The refresh job isolates the `skills` CLI in a temporary
  workspace staging only `.agents/skills` and `skills-lock.json` (see
  [docs/project-skills-updates.md](https://github.com/frostney/known-good-route/blob/main/docs/project-skills-updates.md))
  so directories the CLI detects as another agent's (such as `agent/`) do not
  cause stray writes. An older consumer that still hits this needs its reusable
  workflow ref updated under [Add or upgrade a caller](#add-or-upgrade-a-caller).
  If a run fails with `Skills CLI wrote outside ... isolated workspace`, pin
  `skills-cli-version` back to the last verified version and report the
  regression upstream (or check self-hosted runner configuration).
- App token failure (the publish job's "Create the App token" step): check
  that the App is installed on the repository with **Contents** and **Pull
  requests** set to read and write, and that the caller passes that App's ID
  and a current private key; the step's log carries GitHub's answer.
- Publish permission failure: inspect the thin caller for `actions: read`,
  `contents: write`, `issues: write`, and `pull-requests: write`; then check
  repository Actions policy and whether Actions may create pull requests
  (`gh api repos/<owner>/<repo>/actions/permissions/workflow --jq .can_approve_pull_request_reviews`
  must print `true` for the publish job to create a new pull request with the
  workflow's own token; it otherwise fails with "GitHub Actions is not
  permitted to create or approve pull requests". An existing pull request is
  updated without it, and a caller that passes App credentials does not need
  it). Turning it
  on is a repository setting, so it belongs to the repository's owner, and an
  organization policy can hold it off until it is changed there. Do not
  broaden the read-only refresh job.
- Blocked-refresh issue: a run that fails opens one issue in the consumer,
  titled `Project Agent Skills refresh is blocked (<pr-branch>)`, with the
  failing job's message and the fix; a later run that finishes closes it. A
  deleted or renamed upstream skill is the usual cause: follow the migration
  above. The issue needs repository issues to be enabled.
- A required check does not report on the pull request: list the branch's
  runs; a `pull_request` run with `action_required` is held for approval
  because the workflow's own token published it. Approve it as above, and pass
  App credentials so the next refresh is not held. A green dispatched run does
  not clear the requirement, and the merge refuses with "Required status check
  is expected".
- Existing branch ownership failure: preserve the foreign changes and select a
  dedicated automation branch. Never force-push or delete work to satisfy the
  updater.
- A conflicting or indeterminate draft after a push: compare the head in the
  job summary with the pull request's current head and check its base. Rerun
  the refresh from the default branch. A generated branch can incorporate a
  newer base without rewriting history. Preserve any manual commits separately
  before retrying.
- No-change run: publication is skipped. Check the report job too. If the
  default branch already has the current skills and an older draft remains
  open, inspect its changes and preserve any work that still matters before
  closing it. Rerun to confirm the blocked-refresh issue closes.
- `AGENTS.md` block failure: a corrupt or repeated marker, or an installed
  skill with an invalid `agents-role` or `agents-text`, stops the run. Fix the
  marker or the declaration; never hand-edit text between the markers.

## Declare a skill's role in AGENTS.md

Any installed skill, including a project-authored one, joins the generated
`AGENTS.md` skills block by declaring string entries under its frontmatter
`metadata`:

```yaml
metadata:
  agents-role: ambient
  agents-text: Keep every note short and sourced.
```

Use `ambient` for a standard that always applies and `entry-point` for a
workflow someone starts as `/<name>`. Keep `agents-text` to one short line.
After changing a declaration, let the next scheduled update PR carry the
block, or regenerate it from a KGR checkout at the caller's pinned revision:

```sh
node .github/actions/update-project-skills/update-project-skills.mjs write-agents-block \
  --repository-root /absolute/path/to/consumer --skills-root .
```

Edit `AGENTS.md` outside the `known-good-route:agents` markers only.

## Preserve generated-file ownership

The project skills CLI owns `skills-lock.json` and every `.agents/skills`
directory the lock lists. A directory the lock does not list is
project-authored: the project edits it by hand, and the workflow keeps it but
fails if a refresh or an artifact changes it. Keep inventory edits
project-scoped, review the exact generated diff, and reject collateral changes.
The reusable workflow creates or updates a draft PR only, and an update that
adds a commit returns a ready PR to draft; normal repository review and merge
policy remain outside this playbook.

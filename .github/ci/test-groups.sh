#!/usr/bin/env bash
# These are project selectors. Keep them outside the toolkit.
set -euo pipefail

ordinary=(
  'source/*.Test.pas'
  'packages/*/source/*.Test.pas'
  'tests/integration/*.Test.pas'
)
e2e=(
  'tests/e2e/*.Test.pas'
  'packages/*/tests/e2e/*.Test.pas'
)

binary=./build/lwpt
if [[ ${RUNNER_OS:-} == Windows ]]; then binary+=.exe; fi

case "${1:-}" in
  check)
    exec python3 .github/ci/check_groups.py "$binary" "${ordinary[@]}" -- "${e2e[@]}"
    ;;
  ordinary) exec "$binary" test "${ordinary[@]}" --bail=0 ;;
  e2e)
    # Leave room for short tests to report failures early. The selectors
    # still pick up new programs independently of these two hints.
    order=(
      --priority 'tests/e2e/RegistryMirror.E2E.Test.pas'
      --priority 'tests/e2e/RegistryPublishHostile.E2E.Test.pas'
    )
    exec "$binary" test "${e2e[@]}" --bail=0 "${order[@]}"
    ;;
  diagnostic)
    options=(--jobs=1 --bail=1 --verbose)
    "$binary" test "${ordinary[@]}" "${options[@]}"
    for _ in 1 2; do
      "$binary" test tests/integration/TestScheduling.Test.pas "${options[@]}"
    done
    ;;
  *) echo "expected check, ordinary, e2e or diagnostic" >&2; exit 2 ;;
esac

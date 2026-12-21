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

# Leave room for short tests to report failures early. The selectors
# still pick up new programs independently of these two hints.
order=(
  --priority 'tests/e2e/RegistryMirror.E2E.Test.pas'
  --priority 'tests/e2e/RegistryPublishHostile.E2E.Test.pas'
)

binary=./build/lwpt
if [[ ${RUNNER_OS:-} == Windows ]]; then binary+=.exe; fi

run_group() {
  if [[ ${LWPT_TIMING_TESTS:-} != 1 ]]; then
    exec "$binary" test "$@"
  fi

  # Leave load samples around both passing and failing runs.
  uptime || printf '%s\n' 'load unavailable'
  local rc=0 summary_rc=0
  if [[ $group == e2e ]]; then
    rm -f build/e2e-timings.json
    "$binary" test "$@" --report build/e2e-timings.json || rc=$?
    # A successful run must publish the requested report. If the tests
    # failed, preserve their status even when the report is incomplete.
    if (( rc == 0 )) || [[ -f build/e2e-timings.json ]]; then
      python3 .github/ci/live_timings.py build/e2e-timings.json || summary_rc=$?
    fi
  else
    "$binary" test "$@" || rc=$?
  fi
  uptime || printf '%s\n' 'load unavailable'
  if (( rc != 0 )); then return "$rc"; fi
  return "$summary_rc"
}

group=${1:-}
case "$group" in
  check)
    exec python3 .github/ci/check_groups.py "$binary" "${ordinary[@]}" -- "${e2e[@]}" "${order[@]}"
    ;;
  ordinary) run_group "${ordinary[@]}" --bail=0 ;;
  e2e)
    run_group "${e2e[@]}" --bail=0 "${order[@]}"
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

#!/usr/bin/env bash
# Tests for the coverage floor (ci/coverage-floor.sh, ADR 0138), run by make check (the ci-tests hook): the script's
# verdicts against a floors file of the test's own; that the real floors file and the Makefile wire up every app; and
# that an app's own config and source can't narrow what's measured.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/coverage-floor.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}
ok() { pass=$((pass + 1)); }

command -v jq >/dev/null || { echo "test-coverage-floor.sh: needs jq (mise install)" >&2; exit 2; }

# "../game" and ".game" have floors of 0, so only the app-name check can refuse them.
printf '%s\n' '{"game": 80, "web": 52.5, "zero": 0, "text": "80", "big": 101, "../game": 0, ".game": 0}' >"$tmp/floors.json"

# verdict <name> <want exit> <floors file> <args...>
verdict() {
  local name=$1 want=$2 floors=$3 rc=0
  shift 3
  COVERAGE_FLOORS="$floors" bash "$script" "$@" >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" = "$want" ]; then ok; else bad "$name: exit $rc, want $want: $(tr '\n' ' ' <"$tmp/out")"; fi
}
f="$tmp/floors.json"

verdict "above the floor" 0 "$f" game 83.41
verdict "at the floor" 0 "$f" game 80
verdict "at the floor, written with decimals" 0 "$f" game 80.00
verdict "a decimal floor, above it" 0 "$f" web 52.51
verdict "100%" 0 "$f" game 100
verdict "a floor of 0 takes 0" 0 "$f" zero 0
verdict "just below the floor" 1 "$f" game 79.99
verdict "below a decimal floor" 1 "$f" web 52.49
verdict "no coverage at all" 1 "$f" game 0
if grep -q "below its floor of 80%" "$tmp/out"; then ok; else bad "the failure names the floor"; fi

# A missing or broken measurement fails closed (exit 2), never passes.
verdict "an empty value (the report went missing)" 2 "$f" game ""
for v in "Unknown" "83%" "-1" "100.01" "1e2" " 83" "83 " "0x50" "83.4.1" "NaN"; do
  verdict "a measured value that isn't a percent: [$v]" 2 "$f" game "$v"
done
verdict "an app with no floor" 2 "$f" bots 90
verdict "a floor that isn't a number" 2 "$f" text 90
verdict "a floor above 100" 2 "$f" big 90
verdict "an app name with a path in it" 2 "$f" "../game" 90
verdict "an app name that's a jq expression" 2 "$f" '.game' 90
verdict "one argument" 2 "$f" game
verdict "three arguments" 2 "$f" game 90 90
verdict "no floors file" 2 "$tmp/missing.json" game 90
printf '%s\n' '[80]' >"$tmp/list.json"
verdict "a floors file that isn't an object" 2 "$tmp/list.json" game 90
printf '%s\n' 'not json' >"$tmp/bad.json"
verdict "a floors file that isn't JSON" 2 "$tmp/bad.json" game 90

# Well above the floor: passes, and says to raise it.
verdict "2 points above the floor" 0 "$f" game 82
if grep -q "raise the floor" "$tmp/out"; then ok; else bad "2 points above the floor: a hint to raise it"; fi
verdict "just under 2 points above" 0 "$f" game 81.99
if grep -q "raise the floor" "$tmp/out"; then bad "under 2 points above the floor: no hint"; else ok; fi

# The real floors: one per app, each a percent, and each app's make target checks it.
floors="$here/coverage-floors.json"
if [ "$(jq -c 'keys' "$floors")" = '["bots","game","validator","web"]' ]; then ok; else bad "ci/coverage-floors.json has a floor for each app: $(jq -c 'keys' "$floors")"; fi
if jq -e 'all(.[]; type == "number" and . > 0 and . <= 100)' "$floors" >/dev/null; then ok; else bad "each floor is a percent above 0"; fi
root="$here/.."
makefile="$root/Makefile"
recipe() { awk -v t="$1:" '$1 == t { on = 1; next } on && /^\t/ { print; next } on { exit }' "$makefile"; }
for app in game bots web validator; do
  if grep -qF "bash ../../ci/coverage-floor.sh $app \"\$\$(" <<<"$(recipe "$app")"; then ok; else bad "make $app checks its coverage floor"; fi
done

# What's measured is the Makefile's, not the app's (ADR 0138): vitest runs with the Makefile's flags from an empty
# coverage/, and an app's own vite or vitest config and its src/ can't narrow what counts.
vitest_coverage="$(awk '/^VITEST_COVERAGE = / { on = 1 } on { print; if (!/\\$/) exit }' "$makefile")"
if grep -q '^VITEST_COVERAGE = rm -rf coverage && ' <<<"$vitest_coverage"; then ok; else bad "VITEST_COVERAGE starts from an empty coverage/"; fi
for flag in "./node_modules/.bin/vitest run --coverage.enabled --coverage.provider=v8" "'--coverage.include=src/**'" \
  "--coverage.reporter=json-summary" "--coverage.reportsDirectory=coverage"; do
  if grep -qF -- "$flag" <<<"$vitest_coverage"; then ok; else bad "VITEST_COVERAGE in the Makefile has $flag"; fi
done
for app in game bots web; do
  if grep -qF "\$(VITEST_COVERAGE)" <<<"$(recipe "$app")"; then ok; else bad "make $app runs its unit tests with \$(VITEST_COVERAGE)"; fi
  for config in "$root/apps/$app"/vite*.config.* "$root/apps/$app"/vitest*.config.* "$root/apps/$app"/vitest.workspace.*; do
    [ -e "$config" ] || continue
    if grep -q coverage "$config"; then bad "apps/$app/${config##*/} sets coverage: the Makefile does"; else ok; fi
  done
  hints="$(grep -rlE '(v8|c8|istanbul) ignore' "$root/apps/$app/src" 2>/dev/null)"
  if [ -z "$hints" ]; then ok; else bad "coverage-ignore hints in apps/$app/src: $(tr '\n' ' ' <<<"$hints")"; fi
done

echo "coverage-floor tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

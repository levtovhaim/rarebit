#!/usr/bin/env bash
# Tests for the coverage floor (ci/coverage-floor.sh, ADR 0138), run by make check (the ci-tests hook): the script's
# verdicts against a floors file of the test's own, and that the real floors file and the Makefile wire up every app.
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
makefile="$here/../Makefile"
for app in game bots web validator; do
  recipe="$(awk -v t="$app:" '$1 == t { on = 1; next } on && /^\t/ { print; next } on { exit }' "$makefile")"
  if grep -qF "bash ../../ci/coverage-floor.sh $app \"\$\$(" <<<"$recipe"; then ok; else bad "make $app checks its coverage floor"; fi
done
for app in game bots web; do
  if jq -e '.scripts.test | test("--coverage.enabled") and test("--coverage.include=src/\\*\\*") and test("--coverage.reporter=json-summary")' \
    "$here/../apps/$app/package.json" >/dev/null; then
    ok
  else
    bad "apps/$app: npm test writes the coverage summary of src/"
  fi
done

echo "coverage-floor tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

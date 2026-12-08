#!/usr/bin/env bash
# The coverage floor (ADR 0138): fails when an app's unit-test coverage is below its floor in ci/coverage-floors.json.
#
# Usage: coverage-floor.sh <app> <measured percent>
#
# make game, make bots and make web pass the line coverage of src/ from vitest's coverage-summary.json; make validator
# passes the statement coverage of `go test -coverprofile`. Exit 1: below the floor. Exit 2: no floor for the app, or
# a measured value that isn't a percent (an empty one included, so a coverage report that went missing fails too).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
floors="${COVERAGE_FLOORS:-$here/coverage-floors.json}"

die() {
  echo "coverage-floor.sh: $*" >&2
  exit 2
}

[ "$#" -eq 2 ] || die "usage: coverage-floor.sh <app> <measured percent>"
app=$1
measured=$2
command -v jq >/dev/null || die "needs jq"
[[ "$app" =~ ^[a-z0-9-]+$ ]] || die "not an app name: $(printf '%q' "$app")"
if ! [[ "$measured" =~ ^[0-9]{1,3}(\.[0-9]+)?$ ]] || ! awk -v m="$measured" 'BEGIN { exit !(m <= 100) }'; then
  die "$app: the measured coverage isn't a percent: $(printf '%q' "$measured")"
fi
[ -r "$floors" ] || die "can't read $floors"
floor="$(jq -er --arg a "$app" \
  'if type == "object" then .[$a] else error("not an object") end | select(type == "number" and . >= 0 and . <= 100)' \
  "$floors" 2>/dev/null)" || die "$app has no floor in $floors (a number from 0 to 100)"

if awk -v m="$measured" -v f="$floor" 'BEGIN { exit !(m < f) }'; then
  echo "$app: unit-test coverage is $measured%, below its floor of $floor% (ci/coverage-floors.json, ADR 0138)" >&2
  echo "  Add tests for the code this change left untested. Lowering the floor is a change to ci/coverage-floors.json, with its reason." >&2
  exit 1
fi
echo "$app: unit-test coverage $measured%, floor $floor%"
if awk -v m="$measured" -v f="$floor" 'BEGIN { exit !(m >= f + 2) }'; then
  echo "  It's 2 points or more above the floor: raise the floor in ci/coverage-floors.json to keep it (ADR 0138)."
fi

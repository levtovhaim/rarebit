#!/usr/bin/env bash
# Sorts a ci run's jobs into failures and macOS legs GitHub dropped (ADR 0132), for ci-ok and the report on main.
#
# Usage: run-jobs.sh <dropped-checks|failed|dropped> <jobs.json>
#   jobs.json  the run attempt's jobs, as one JSON list: the API's .jobs of
#              repos/<repo>/actions/runs/<id>/attempts/<n>/jobs, every page (gh api --paginate --jq '.jobs[]' | jq -s .)
#
#   dropped-checks  the checks whose jobs all finished, and whose only jobs that didn't pass were dropped macOS legs, as
#                   a JSON list (["native"]): the name of a job a check calls is "<check> (<os>) / <job>", or "<check> / <job>"
#   failed          one line per job that failed, tab-separated: its name, its conclusion, its failed steps
#   dropped         one line per dropped macOS leg: its name
#
# A dropped leg: GitHub's hosted macOS pool queued it, then cancelled it without ever giving it a runner (ADR 0103):
# a job on a macOS label, cancelled, with no runner and no step. A macOS job that got a runner and then failed or
# was cancelled is a failure like any other, and so is a cancelled job on any other OS. A job that hasn't finished
# (the one asking) is neither. Exits 2 on bad input.
set -euo pipefail

die() {
  printf 'run-jobs: %s\n' "$*" >&2
  exit 2
}

[ "$#" -eq 2 ] || die "usage: run-jobs.sh <dropped-checks|failed|dropped> <jobs.json>"
mode=$1
file=$2
command -v jq >/dev/null || die "needs jq"
[ -f "$file" ] || die "no jobs file at $(printf '%q' "$file")"
jq -e 'type == "array" and length > 0 and all(.[]; type == "object" and (.name | type) == "string" and (.status | type) == "string")' \
  "$file" >/dev/null 2>&1 || die "$(printf '%q' "$file") isn't a run's jobs (a JSON list of jobs, each with a name and a status)"

read -r -d '' defs <<'JQ' || true
def finished: .status == "completed";
def red: finished and ((.conclusion // "") | IN("success", "skipped") | not);
def dropped: finished and .conclusion == "cancelled" and ((.labels // []) | any(type == "string" and startswith("macos")))
  and ((.runner_id // 0) == 0) and ((.runner_name // "") == "") and ((.steps // []) | length == 0);
def check: .name | sub(" / .*$"; "") | sub(" \\([^()]*\\)$"; "");
def clean: tostring | gsub("[\t\r\n]"; " ");
JQ

case "$mode" in
  dropped-checks)
    # Every job of the check, not just its red ones: a leg the API still shows as running may yet fail.
    jq -c "$defs"'group_by(check) | map(select(all(.[]; finished and ((red | not) or dropped)) and any(.[]; dropped)) | .[0] | check)' "$file"
    ;;
  failed)
    jq -r "$defs"'.[] | select(red and (dropped | not))
      | [(.name | clean), ((.conclusion // "none") | clean), ([(.steps // [])[] | select(.conclusion == "failure") | .name | clean] | join("; "))]
      | @tsv' "$file"
    ;;
  dropped)
    jq -r "$defs"'.[] | select(dropped) | .name | clean' "$file"
    ;;
  *)
    die "unknown mode $(printf '%q' "$mode"): dropped-checks, failed or dropped"
    ;;
esac

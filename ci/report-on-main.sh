#!/usr/bin/env bash
# Reports a red run on main, ci's or the macOS tests' (ADRs 0132, 0191): one issue, "ci: a check failed on main",
# opened by the first red run and commented on by each one after it while it's open, so a red main is never silent and
# never a pile of duplicates. Each report names every failed job with its failed steps, and the run's link. A macOS
# job GitHub dropped (ADR 0103) isn't a failure: the report names it apart, and a run where nothing else failed
# reports nothing.
#
# Inputs (environment): GH_REPO, RUN_ID, RUN_ATTEMPT, RUN_URL, SHA, and GH_TOKEN for gh (actions: read, issues:
# write). WORKFLOW is the workflow's name in the report (default: ci). JOBS_FILE, when set, is the run's jobs
# (ci/run-jobs.sh's input) instead of asking the API: for the tests.
# Exits 0 when there's nothing to report, or the report went out; 1 when it couldn't go out, or the API doesn't show
# yet what failed; 2 on bad input.
# shellcheck disable=SC2016 # the backticks in single quotes are Markdown code, not command substitutions
set -euo pipefail

die() {
  printf 'report-on-main: %s\n' "$*" >&2
  exit 2
}

title="ci: a check failed on main"
here="$(cd "$(dirname "$0")" && pwd)"
for v in GH_REPO RUN_ID RUN_ATTEMPT RUN_URL SHA; do
  [ -n "${!v:-}" ] || die "$v isn't set"
done
[[ $SHA =~ ^[0-9a-f]{7,40}$ ]] || die "SHA isn't a commit"
workflow="${WORKFLOW:-ci}"
[[ $workflow =~ ^[a-z][a-z0-9\ -]*$ ]] || die "WORKFLOW isn't a workflow's name"
command -v gh >/dev/null || die "needs gh"
command -v jq >/dev/null || die "needs jq"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
jobs="${JOBS_FILE:-}"
if [ -z "$jobs" ]; then
  jobs="$tmp/jobs.json"
  gh api --paginate "repos/$GH_REPO/actions/runs/$RUN_ID/attempts/$RUN_ATTEMPT/jobs?per_page=100" --jq '.jobs[]' |
    jq -s . >"$jobs"
fi

failed="$(bash "$here/run-jobs.sh" failed "$jobs")"
dropped="$(bash "$here/run-jobs.sh" dropped "$jobs")"
# ci-ok fails whenever anything else did: name it only when it's the one red job (its table says why).
others="$(awk -F'\t' '$1 != "ci-ok"' <<<"$failed")"
[ -z "$others" ] || failed="$others"
if [ -z "$failed" ]; then
  # This job starts because something didn't pass. The API can lag, and still show the job that failed as running: say
  # so with a red report, instead of taking it for a run with nothing but drops.
  unfinished="$(jq -r '[.[] | select(.status != "completed" and .name != "report a failure on main") | .name] | join(", ")' "$jobs")"
  if [ -z "$dropped" ] || [ -n "$unfinished" ]; then
    printf 'report-on-main: a job did not pass, and the API lists none as failed (not finished: %s): read the run, %s\n' "${unfinished:-none}" "$RUN_URL" >&2
    exit 1
  fi
  echo "nothing failed on main at ${SHA:0:7} but dropped macOS jobs: no report"
  [ -z "$dropped" ] || while IFS= read -r leg; do echo "  dropped: $leg"; done <<<"$dropped"
  exit 0
fi

# A table cell: no pipe can end it early, no backtick can open code.
# shellcheck disable=SC2001 # one sed escapes both characters; two expansions would be harder to read
cell() { sed -e 's/[|`]/\\&/g' <<<"$1"; }
{
  printf 'The `%s` workflow failed on `main` at %s: %s\n\n' "$workflow" "${SHA:0:7}" "$RUN_URL"
  printf '| job | result | failed step |\n|---|---|---|\n'
  while IFS=$'\t' read -r name conclusion steps; do
    printf '| %s | %s | %s |\n' "$(cell "$name")" "$(cell "$conclusion")" "$(cell "${steps:-–}")"
  done <<<"$failed"
  if [ -n "$dropped" ]; then
    printf '\nNot counted: GitHub dropped these macOS jobs (cancelled without a runner, ADR 0103), and the next macOS run tries again:\n'
    while IFS= read -r name; do printf -- '- %s\n' "$(cell "$name")"; done <<<"$dropped"
  fi
} >"$tmp/report.md"
cat "$tmp/report.md"

# The open issue is the one this workflow opened (GitHub Actions' own app), with this exact title: an issue anyone
# else opens with the same title gets no comments.
open="$(gh issue list --repo "$GH_REPO" --state open --app github-actions --search "\"$title\" in:title" --limit 100 \
  --json number,title | jq -r --arg t "$title" '[.[] | select(.title == $t) | .number] | min // empty')"
if [ -n "$open" ]; then
  gh issue comment "$open" --repo "$GH_REPO" --body-file "$tmp/report.md"
  echo "commented on issue #$open"
else
  {
    printf 'Every red run of `ci` or of the macOS tests on `main` comments here while this issue is open (ADR 0132). Each comment names the failed jobs and the run; the runbook is `docs/runbooks/ci-checks.md`, "On main". Close this issue once `main` is green again: the next red run opens a new one.\n\n'
    cat "$tmp/report.md"
  } >"$tmp/issue.md"
  gh issue create --repo "$GH_REPO" --title "$title" --body-file "$tmp/issue.md"
fi

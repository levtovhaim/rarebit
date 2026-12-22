#!/usr/bin/env bash
# The CI queue-time check (ADR 0167; its reads and its report bounded by ADR 0176): how long CI jobs wait for a
# runner, per runner label, read from the jobs API, and one issue when a label waits past its limit in
# ci/queue-time.yaml. It's the alert the fallback runbook names (docs/runbooks/ci-runner-fallback.md): it says when to
# look at RUNNER_FLEET, and never switches it itself.
#
# A job's queue time is created_at -> started_at, as plat bench ci measures it (ADR 0065): from GitHub queueing the job
# to a runner taking it. A job still queued counts with the time it has waited so far (a lower bound). The jobs are
# grouped by the label they asked for, which is one runner pool: the classes ci/runner-policy.yaml sends to one label
# share its queue, so the report names them per label. Two findings:
#   over     a label's p95 (nearest rank, a value that was measured) over its fleet and OS's limit, judged only over
#            at least min_jobs jobs
#   stuck    a job still queued past stuck_minutes, and no job on its label started since it was queued: the label
#            isn't being served (like runner-policy.yml's verify, ci/probe-verdict.sh, for any job)
# A job that never got a runner (GitHub cancelled it, or its run was cancelled, before a runner took it; skipped jobs
# never asked for one) has no queue time, and isn't counted; each label's count of them is shown apart.
#
# Inputs (environment):
#   GH_REPO            owner/name
#   GH_TOKEN           for gh: actions: read, and issues: write when REPORT=issue
#   REPORT             issue: open the issue, or comment on the open one; print (the default): print only
#   RUN_URL            the run's link, for the report
#   JOBS_FILE          the jobs as one JSON list, instead of asking the API (the tests)
#   NOW                the time, in epoch seconds (default: the clock)
#   QUEUE_TIME_CONFIG  the limits (default: queue-time.yaml next to this script)
#   RUNNER_POLICY      the policy (default: runner-policy.yaml next to this script)
# Exits 0 when nothing is over, or the report went out, or REPORT=print; 1 when the API couldn't be read or the
# report couldn't go out; 2 on bad input.
# shellcheck disable=SC2016 # the backticks in single quotes are Markdown code, not command substitutions
set -euo pipefail

die() {
  printf 'queue-time: %s\n' "$*" >&2
  exit 2
}

title="ci: runner queue time over its limit"
here="$(cd "$(dirname "$0")" && pwd)"
config="${QUEUE_TIME_CONFIG:-$here/queue-time.yaml}"
policy="${RUNNER_POLICY:-$here/runner-policy.yaml}"
report="${REPORT:-print}"
now="${NOW:-$(date +%s)}"
case "$report" in
  issue | print) ;;
  *) die "REPORT is $(printf '%q' "$report"): use issue or print" ;;
esac
[[ $now =~ ^[0-9]+$ ]] || die "NOW isn't a time in epoch seconds"
[ -n "${GH_REPO:-}" ] || die "GH_REPO isn't set"
[[ $GH_REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "GH_REPO isn't owner/name"
command -v jq >/dev/null || die "needs jq"
grep -qE 'version v?4\.' <<<"$(yq --version 2>/dev/null || true)" || die "needs mikefarah yq v4"
for f in "$config" "$policy"; do [ -f "$f" ] || die "no file at $(printf '%q' "$f")"; done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The limits, checked: one document, whole numbers above zero, and a p95 limit for every fleet and OS the policy has a
# runner label for (a label added there without one here would never be judged).
# Each file is read as the list of its YAML documents, checked, and then kept as its one document.
yq -o=json -I0 '.' "$config" | jq -s . >"$tmp/config-docs.json" 2>/dev/null || die "can't read $(printf '%q' "$config")"
yq -o=json -I0 '.' "$policy" | jq -s . >"$tmp/policy-docs.json" 2>/dev/null || die "can't read $(printf '%q' "$policy")"
problem="$(jq -rn --slurpfile c "$tmp/config-docs.json" --slurpfile p "$tmp/policy-docs.json" '
  def count: type == "number" and . == floor and . > 0;
  $c[0] as $cd | $p[0] as $pd
  | if ($cd | length) != 1 then "the limits file has \($cd | length) YAML documents: use one" else $cd[0] |
  if type != "object" then "the limits file isn'"'"'t a map"
  elif (.window_hours | count | not) then "window_hours must be a whole number of hours above 0"
  elif (.min_jobs | count | not) then "min_jobs must be a whole number above 0"
  elif (.stuck_minutes | count | not) then "stuck_minutes must be a whole number of minutes above 0"
  elif (.max_runs | count | not) then "max_runs must be a whole number above 0"
  elif (.p95_minutes | type) != "object" then "p95_minutes must map each fleet to its OSes"
  elif ($pd | length) != 1 or ($pd[0] | type) != "object" or ($pd[0].fleets | type) != "object"
    then "the runner policy has no fleets"
  else .p95_minutes as $lim
    | [$pd[0].fleets | to_entries[] | .key as $f | .value | keys[] | . as $os
       | select(($lim[$f] // {})[$os] | count | not) | "\($f).\($os)"]
    | if length > 0 then "p95_minutes needs a whole number of minutes above 0 for \(join(", ")) (ci/runner-policy.yaml has a runner there)"
      else empty end
  end end')" || die "couldn't check $(printf '%q' "$config")"
[ -z "$problem" ] || die "$(printf '%q' "$config"): $problem"
jq '.[0]' "$tmp/config-docs.json" >"$tmp/config.json"
jq '.[0]' "$tmp/policy-docs.json" >"$tmp/policy.json"
window_hours="$(jq '.window_hours' "$tmp/config.json")"

# The jobs: those of every run created in the window, and of every run still waiting or running, whatever its age (a
# job can wait up to a day for a self-hosted runner), every attempt of each. A run that waits for a maintainer's
# approval (a fork's pull request) has no jobs, and anyone can make one: those aren't read. At most max_runs runs are
# read, one API call each, from a budget every workflow of the repository shares: the runs still waiting or running
# first (a stuck job is in one), then the newest of the window (ADR 0176).
jobs="${JOBS_FILE:-}"
left_out=0
if [ -z "$jobs" ]; then
  command -v gh >/dev/null || die "needs gh"
  since="$(date -u -d "@$((now - window_hours * 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  max_runs="$(jq '.max_runs' "$tmp/config.json")"
  api="repos/$GH_REPO/actions/runs"
  ids='.workflow_runs[] | select(.conclusion != "action_required") | .id'
  # %3E%3D is >=, encoded: the created filter takes a range
  gh api --paginate "$api?created=%3E%3D$since&per_page=100" --jq "$ids" >"$tmp/window" ||
    { echo "::error::couldn't list the runs created since $since"; exit 1; }
  : >"$tmp/active"
  for status in queued in_progress; do
    gh api --paginate "$api?status=$status&per_page=100" --jq "$ids" >>"$tmp/active" ||
      { echo "::error::couldn't list the $status runs"; exit 1; }
  done
  sort -un "$tmp/active" | tail -n "$max_runs" >"$tmp/first"
  room=$((max_runs - $(wc -l <"$tmp/first")))
  { sort -un "$tmp/window" | grep -vxFf "$tmp/first" || true; } | tail -n "$room" >"$tmp/newest"
  cat "$tmp/first" "$tmp/newest" >"$tmp/ids"
  left_out=$(($(sort -un "$tmp/active" "$tmp/window" | wc -l) - $(wc -l <"$tmp/ids")))
  jobs="$tmp/jobs.json"
  while read -r id; do
    [[ $id =~ ^[0-9]+$ ]] || continue
    gh api --paginate "$api/$id/jobs?filter=all&per_page=100" --jq '.jobs[]
      | {name, workflow_name, run_id, run_attempt, status, conclusion, labels, runner_name, runner_group_name,
         created_at, started_at, completed_at}' || exit 1
  done <"$tmp/ids" | jq -s . >"$jobs" || { echo "::error::couldn't read the runs' jobs"; exit 1; }
  echo "read $(jq length "$jobs") jobs of $(wc -l <"$tmp/ids") runs since $since; left out $left_out runs past max_runs"
fi
[ -f "$jobs" ] || die "no jobs file at $(printf '%q' "$jobs")"
jq -e 'type == "array" and all(.[]; type == "object" and (.status | type) == "string" and (.created_at | type) == "string")' \
  "$jobs" >/dev/null 2>&1 || die "$(printf '%q' "$jobs") isn't a list of jobs (each with a status and a created_at)"

# The verdict, as one JSON object: a row per label, the findings, and the counts.
jq --slurpfile c "$tmp/config.json" --slurpfile p "$tmp/policy.json" --argjson now "$now" '
  $c[0] as $cfg | $p[0] as $pol
  | def t: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    # a name from the API, safe in a Markdown table, in a comment and in the log of a run: no control characters, no
    # backtick, no pipe, and no "##[", which a runner reads as a workflow command anywhere in a line
    def clean: tostring | gsub("[[:cntrl:]]"; " ") | gsub("[`|]"; "'"'"'") | gsub("##\\["; "## [") | .[0:120];
    # nearest rank, in whole numbers: the ceil(p * n / 100)-th value of the sorted list
    def rank(p): if length == 0 then null else .[((p * length + 99) / 100 | floor) - 1] end;
  ($now - $cfg.window_hours * 3600) as $since
  | ($cfg.stuck_minutes * 60) as $stuck_after
  | [$pol.fleets | to_entries[] | .key as $f | .value | to_entries[] | {label: .value, fleet: $f, os: .key}] as $known
  | [$pol.classes // {} | to_entries[] | .key as $class | .value | to_entries[]
      | {class: $class, label: (($pol.fleets[.value] // {})[.key] // "")}] as $routes
  | ($pol.runner_groups // {} | to_entries | map({(.value): .key}) | add // {}) as $fleet_of_group
  # Each job as it stood at $now, so a verdict depends on $now alone: a job created later is left out, and one that
  # started, or was dropped, later was still waiting then. Only a job GitHub has queued for a runner waits: one held
  # for an approval of its environment (status waiting, pending or requested) does not.
  | map(select(.created_at | t <= $now))
  | map(
      ((.labels // []) | map(tostring) | join(",") | clean) as $asked
      # GitHub matches labels whatever their case, so Ubuntu-24.04 is the row of ubuntu-24.04.
      | (first($known[] | select((.label | ascii_downcase) == ($asked | ascii_downcase))) // null) as $k
      | ($k.label // $asked) as $label
      # A label outside the policy: its runner group says its fleet; with no runner yet, a GitHub-hosted label is
      # GitHub-shaped (ubuntu-22.04), and any other is no fleet of ours: no limit, but it can still be stuck.
      | {
          label: $label,
          fleet: ($k.fleet // $fleet_of_group[.runner_group_name // ""] //
                  (if $label | test("^(ubuntu|windows|macos)-"; "i") then "github" else "unknown" end)),
          os: ($k.os // ($label | ascii_downcase | if test("windows") then "windows" elif test("macos") then "macos" else "linux" end)),
          name: (.name // "?" | clean),
          workflow: (.workflow_name // "?" | clean),
          run: (.run_id // 0),
          created: (.created_at | t),
          started: (if .started_at then .started_at | t else null end),
          completed: (if .completed_at then .completed_at | t else null end),
          had_runner: ((.runner_name // "") != ""),
          status: (.status | tostring),
          conclusion: (.conclusion // "" | tostring)
        }
      | . + {state: (
          if .had_runner and .started != null and .started <= $now then "ran"
          elif .status == "queued" or (.had_runner and .started != null and .started > $now) then "waiting"
          elif .status == "completed" and .conclusion != "skipped" and (.had_runner | not) then
            (if .completed != null and .completed > $now then "waiting" else "no runner" end)
          else "other" end)}
      | . + {wait: (if .state == "ran" then ([.started - .created, 0] | max)
                    elif .state == "waiting" then ([$now - .created, 0] | max) else null end)}
    )
  # In the window: a job that started in it, a job that was dropped in it, and every job still waiting.
  | map(select(.state == "waiting" or (.state == "ran" and .started >= $since)
               or (.state == "no runner" and (.completed // .created) >= $since)))
  | . as $jobs
  | (group_by(.label) | map(
      # A job with no runner yet may not say its fleet, and one on the same label that ran does.
      ((map(select(.fleet != "unknown")) | first) // .[0]) as $first
      | ([.[] | select(.wait != null) | .wait] | sort) as $waits
      | (($cfg.p95_minutes[$first.fleet] // {})[$first.os] // null) as $limit_min
      | {
          label: $first.label, fleet: $first.fleet, os: $first.os,
          classes: ([$routes[] | select(.label == $first.label) | .class] | unique),
          jobs: ($waits | length),
          median: ($waits | rank(50)),
          p95: ($waits | rank(95)),
          longest: ($waits | last),
          limit: (if $limit_min then $limit_min * 60 else null end),
          no_runner: ([.[] | select(.state == "no runner")] | length),
          stuck: [.[] | select(.state == "waiting" and .wait > $stuck_after) | . as $w
                  | select(any($jobs[]; .label == $w.label and .state == "ran" and .started > $w.created) | not)
                  | {name, workflow, run, wait}]
        }
      | . + {verdict: (
          if .limit == null then "no limit"
          elif .jobs < $cfg.min_jobs then "too few jobs"
          elif .p95 > .limit then "over"
          else "ok" end)}
    )) as $rows
  | {
      since: $since, window_hours: $cfg.window_hours, min_jobs: $cfg.min_jobs, stuck_minutes: $cfg.stuck_minutes,
      rows: $rows,
      findings: ([$rows[] | select(.verdict == "over") | "over:\(.label)"]
                 + [$rows[] | select((.stuck | length) > 0) | "stuck:\(.label)"] | sort),
      counted: ([$rows[].jobs] | add // 0),
      no_runner: ([$rows[].no_runner] | add // 0)
    }' "$jobs" >"$tmp/verdict.json" || die "couldn't judge the jobs in $(printf '%q' "$jobs")"

# The report, in Markdown: the table, the stuck jobs, what wasn't counted, and a last line the next run compares with.
# Its size is bounded whatever the API returns (an issue body holds 65,536 characters): at most 50 label rows, those
# with a finding first, and 20 stuck jobs; each name is at most 120 characters (clean, above; ADR 0176).
jq -r --arg url "${RUN_URL:-}" --argjson now "$now" --argjson left_out "$left_out" '
  def dur: if . == null then "–" elif . < 60 then "\(.) s" else "\((. / 6 | floor) / 10) min" end;
  def code: "`\(.)`";
  def at: strftime("%Y-%m-%d %H:%M UTC");
  def found: .verdict == "over" or (.stuck | length) > 0;
  (.rows | sort_by([(if found then 0 else 1 end), .label])) as $rows
  | ([$rows[] | .label as $l | .stuck[] | . + {label: $l}]) as $stuck
  | "Runner queue time (created → started) for the jobs of the last \(.window_hours) hours, read at \($now | at)"
    + (if $url != "" then ", run \($url)" else "" end)
    + ". The limits, and why: `ci/queue-time.yaml` (ADR 0167). What to do: `docs/runbooks/ci-runner-fallback.md`.",
  "",
  (if ($rows | length) == 0 then "No job started, waited or was dropped in the window." else
  "| runner label | fleet | OS | classes on it | jobs | median | p95 | longest | p95 limit | no runner | verdict |",
  "|---|---|---|---|---|---|---|---|---|---|---|" end),
  ($rows[0:50][] | "| \(.label | code) | \(.fleet) | \(.os) | \(if (.classes | length) > 0 then (.classes | join(", ")) else "–" end) | \(.jobs) | \(.median | dur) | \(.p95 | dur) | \(.longest | dur) | \(.limit | dur) | \(.no_runner) | \(if .verdict == "over" then "**over**" else .verdict end) |"),
  (if ($rows | length) > 50 then
     "", "And \(($rows | length) - 50) more labels, not shown (\([$rows[50:][] | select(found)] | length) of them over their limit or stuck)."
   else empty end),
  (if ($stuck | length) > 0 then
     "", "Still waiting after \(.stuck_minutes) minutes, with no other job on their label started since they were queued:",
     ($stuck[0:20][] | "- \(.name | code) (\(.workflow | code), run \(.run)) on \(.label | code): \(.wait | dur) so far"),
     (if ($stuck | length) > 20 then "- and \(($stuck | length) - 20) more" else empty end)
   else empty end),
  "",
  "A p95 is judged over \(.min_jobs) jobs or more (fewer: \"too few jobs\"). Not counted: \(.no_runner) jobs that never got a runner (GitHub cancelled them, or their run was cancelled, while they waited), shown per label under \"no runner\"; skipped jobs never asked for one; runs waiting for a maintainer'"'"'s approval have no jobs."
    + (if $left_out > 0 then " Left out: the jobs of \($left_out) runs, the oldest of the window, past `max_runs`." else "" end),
  "",
  # One token per finding, with nothing but letters, digits and :._,- in it, so no label can pass for two findings;
  # the first 50 and a count of the rest.
  "<!-- queue-time: \(if (.findings | length) > 0
      then (.findings[0:50] | map(gsub("[^A-Za-z0-9:._,-]"; "_")) | join(" "))
        + (if (.findings | length) > 50 then " +\((.findings | length) - 50)" else "" end)
      else "none" end) -->"
' "$tmp/verdict.json" >"$tmp/report.md"
cat "$tmp/report.md"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$tmp/report.md" >>"$GITHUB_STEP_SUMMARY"; fi
marker="$(tail -n 1 "$tmp/report.md")"
jq -r '.findings[0:20][]' "$tmp/verdict.json" | while read -r finding; do
  echo "::warning::queue time: ${finding%%:*} on ${finding#*:} (docs/runbooks/ci-runner-fallback.md)"
done

[ "$report" = issue ] || exit 0

# One issue at a time, opened by GitHub Actions with exactly this title (like ci: a check failed on main, ADR 0132).
# Each run comments only when its findings differ from the last report's, the marker line, so a slow day is one
# comment, not one an hour; and it says once when every label is back under its limit. Closing the issue is a person's.
command -v gh >/dev/null || die "needs gh"
open="$(gh issue list --repo "$GH_REPO" --state open --app github-actions --search "\"$title\" in:title" --limit 100 \
  --json number,title | jq -r --arg t "$title" '[.[] | select(.title == $t) | .number] | min // empty')" ||
  { echo "::error::couldn't list the open issues"; exit 1; }
has_findings="$(jq '.findings | length > 0' "$tmp/verdict.json")"
if [ -z "$open" ]; then
  if [ "$has_findings" != true ]; then
    echo "every label is under its limit, and no issue is open: no report"
    exit 0
  fi
  {
    printf 'A runner label waited past its limit in `ci/queue-time.yaml`. The hourly `runner queue time` workflow comments here when what it finds changes, and once when every label is back under its limit (ADR 0167). Decide with `docs/runbooks/ci-runner-fallback.md` whether to switch `RUNNER_FLEET`; close this issue when nothing is left to do: the next finding opens a new one.\n\n'
    cat "$tmp/report.md"
  } >"$tmp/issue.md"
  gh issue create --repo "$GH_REPO" --title "$title" --body-file "$tmp/issue.md" || { echo "::error::couldn't open the issue"; exit 1; }
  exit 0
fi

# The last report on the open issue: the marker of its latest comment by GitHub Actions, or of its body (anyone can
# comment on a public issue, so only this workflow's comments count). If they can't be read, the run comments: a
# repeated report is better than a missed one.
last="$({
  gh api "repos/$GH_REPO/issues/$open" --jq '.body // ""'
  gh api --paginate "repos/$GH_REPO/issues/$open/comments?per_page=100" \
    --jq '.[] | select(.user.login == "github-actions[bot]") | .body'
} | tr -d '\r' | grep -E '^<!-- queue-time: .* -->$' | tail -n 1)" || true
if [ "$last" = "$marker" ]; then
  echo "the same as the last report on issue #$open: no comment"
  exit 0
fi
if [ "$has_findings" != true ]; then
  {
    printf 'Every runner label is back under its limit. Close this issue if nothing is left to do (and set `RUNNER_FLEET` back to `policy` if it was switched: the runbook'"'"'s "Roll back").\n\n'
    cat "$tmp/report.md"
  } >"$tmp/comment.md"
else
  cp "$tmp/report.md" "$tmp/comment.md"
fi
gh issue comment "$open" --repo "$GH_REPO" --body-file "$tmp/comment.md" || { echo "::error::couldn't comment on issue #$open"; exit 1; }
echo "commented on issue #$open"

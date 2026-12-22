#!/usr/bin/env bash
# Tests for ci/queue-time.sh and .github/workflows/queue-time.yml (ADR 0167), run by make check (the ci-tests hook).
# gh is a fake here: nothing reaches GitHub.
#   Part 1: the verdict, on job lists shaped like the API's: the p95 rule, the stuck rule, what isn't counted.
#   Part 2: bad input is refused before anything is read; the shipped limits cover the shipped policy.
#   Part 3: one issue, a comment only when the findings change, and once when they clear.
#   Part 4: reading the jobs from the API.
#   Part 5: the workflow: only main's code writes the issue, and never from the fleet it watches.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/queue-time.sh"
workflow="$here/../.github/workflows/queue-time.yml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}
ok() { pass=$((pass + 1)); }

for tool in jq yq; do
  command -v "$tool" >/dev/null || { echo "test-queue-time.sh: needs $tool (mise install)" >&2; exit 2; }
done

# The limits and the policy the verdicts below are judged with, so they don't move when the real ones do.
cfg="$tmp/limits.yaml"
cat >"$cfg" <<'EOF'
window_hours: 6
min_jobs: 5
stuck_minutes: 30
max_runs: 300
p95_minutes:
  github: {linux: 5, windows: 5, macos: 15}
  vendor: {linux: 10, windows: 10}
EOF
pol="$tmp/policy.yaml"
cat >"$pol" <<'EOF'
fleets:
  github: {linux: ubuntu-24.04, windows: windows-2022, macos: macos-26}
  vendor: {linux: vendor-linux, windows: vendor-windows}
runner_groups: {github: GitHub Actions, vendor: vendor}
classes:
  heavy-build: {linux: vendor, windows: github, macos: github}
  e2e: {linux: vendor, windows: vendor}
  gate: {linux: github}
EOF
vendor_linux=vendor-linux
vendor_windows=vendor-windows
gh_linux=ubuntu-24.04
now="$(jq -rn '"2026-12-10T12:00:00Z" | fromdateiso8601')"

# ran <label> <waited s> [started minutes ago, default 60] [name]: a job a runner took. A negative "ago" starts it
# after now: at now, it was still waiting.
ran() {
  jq -nc --argjson now "$now" --arg l "$1" --argjson w "$2" --argjson ago "${3:-60}" --arg n "${4:-job}" '
    ($now - $ago * 60) as $s
    | {name: $n, workflow_name: "ci", run_id: 1, run_attempt: 1, status: "completed", conclusion: "success",
       labels: [$l], runner_name: "runner 1", runner_group_name: "", created_at: ($s - $w | todate),
       started_at: ($s | todate), completed_at: ($s + 60 | todate)}'
}
# waiting <label> <waited s> [name]: a job GitHub has queued, that no runner has taken yet
waiting() {
  jq -nc --argjson now "$now" --arg l "$1" --argjson w "$2" --arg n "${3:-job}" '
    {name: $n, workflow_name: "ci", run_id: 2, run_attempt: 1, status: "queued", conclusion: null, labels: [$l],
     runner_name: "", runner_group_name: "", created_at: ($now - $w | todate), started_at: null, completed_at: null}'
}
# dropped <label> [dropped minutes ago, default 30]: cancelled after waiting 10 minutes, never got a runner
dropped() {
  jq -nc --argjson now "$now" --arg l "$1" --argjson ago "${2:-30}" '
    ($now - $ago * 60) as $c
    | {name: "job", workflow_name: "ci", run_id: 3, run_attempt: 1, status: "completed", conclusion: "cancelled",
       labels: [$l], runner_name: "", runner_group_name: "", created_at: ($c - 600 | todate), started_at: null,
       completed_at: ($c | todate)}'
}
# skipped <label>: a job its run skipped: it never asked for a runner
skipped() {
  jq -nc --argjson now "$now" --arg l "$1" '
    {name: "job", workflow_name: "ci", run_id: 4, run_attempt: 1, status: "completed", conclusion: "skipped",
     labels: [$l], runner_name: "", created_at: ($now - 3600 | todate), started_at: null,
     completed_at: ($now - 3600 | todate)}'
}
# held <label> <waited s>: a job held for its environment's approval, not for a runner
held() { waiting "$1" "$2" | jq -c '.status = "waiting"'; }
# rep <n> <builder> <args...>: n copies of one job
rep() {
  local n=$1 line i
  shift
  line="$("$@")"
  for ((i = 0; i < n; i++)); do printf '%s\n' "$line"; done
}
# jobs_file <job lines...>: the jobs as one JSON list, in a file; prints its path
jobs_file() {
  local f
  f="$(mktemp "$tmp/jobs.XXXXXX")"
  printf '%s\n' "$@" | grep -v '^$' | jq -s . >"$f"
  printf '%s' "$f"
}

# judge <jobs file> [env...]: the check in print mode, with the limits above; output in $tmp/out, exit in $rc
judge() {
  local f=$1
  shift
  rc=0
  env GH_REPO=o/r NOW="$now" JOBS_FILE="$f" QUEUE_TIME_CONFIG="$cfg" RUNNER_POLICY="$pol" REPORT=print "$@" \
    bash "$script" >"$tmp/out" 2>&1 || rc=$?
}
findings() { sed -nE 's/^<!-- queue-time: (.*) -->$/\1/p' "$tmp/out"; }
# row <label>: the label's row of the report's table
row() { grep -F "| \`$1\` |" "$tmp/out"; }
# expect <name> <findings> <job lines...>
expect() {
  local name=$1 want=$2 got
  shift 2
  judge "$(jobs_file "$@")"
  got="$(findings)"
  if [ "$rc" = 0 ] && [ "$got" = "$want" ]; then
    ok
  else
    bad "$name: findings [$got] (exit $rc), want [$want]"
    cat "$tmp/out" >&2
  fi
}

# --- Part 1: the verdict --------------------------------------------------------------------------------------
expect "20 quick starts: nothing to report" none "$(rep 20 ran $vendor_linux 30)"
if row $vendor_linux | grep -qF '| 20 | 30 s | 30 s | 30 s | 10 min | 0 | ok |'; then ok; else bad "the row has the count, median, p95, longest, limit"; row $vendor_linux >&2; fi
if row $vendor_linux | grep -qF '| e2e, heavy-build |'; then ok; else bad "the row names the classes the policy sends to the label"; fi

# The p95 of 20 waits is the 19th (nearest rank): one slow start in 20 is the 5% it leaves out, two are not.
expect "a p95 at the limit isn't over it" none "$(rep 18 ran $vendor_linux 30)" "$(rep 2 ran $vendor_linux 600)"
expect "a p95 a second past the limit is over it" "over:$vendor_linux" "$(rep 18 ran $vendor_linux 30)" "$(rep 2 ran $vendor_linux 601)"
expect "one slow start in 20: not over" none "$(rep 19 ran $vendor_linux 30)" "$(ran $vendor_linux 3000)"
expect "two slow starts in 20: over" "over:$vendor_linux" "$(rep 18 ran $vendor_linux 30)" "$(rep 2 ran $vendor_linux 3000)"
if row $vendor_linux | grep -qF '| 20 | 30 s | 50 min | 50 min | 10 min | 0 | **over** |'; then ok; else bad "an over row shows its p95 and says over"; row $vendor_linux >&2; fi
# Nearest rank rounds up: the p95 of 10 is the 10th, their longest.
expect "one slow start in 10: the p95 of 10 is their longest" "over:$vendor_linux" "$(rep 9 ran $vendor_linux 30)" "$(ran $vendor_linux 3000)"
if grep -qxF "::warning::queue time: over on $vendor_linux (docs/runbooks/ci-runner-fallback.md)" "$tmp/out"; then ok; else bad "a finding is a warning on the run"; fi

expect "4 jobs, all slow: too few to judge" none "$(rep 4 ran $vendor_linux 3000)"
if row $vendor_linux | grep -qF '| too few jobs |'; then ok; else bad "a label under min_jobs says too few jobs"; fi
expect "5 jobs, all slow: judged, over" "over:$vendor_linux" "$(rep 5 ran $vendor_linux 3000)"

expect "GitHub's Linux limit is its own: 5 minutes" "over:$gh_linux" "$(rep 10 ran $gh_linux 301)"
expect "GitHub's Linux at 5 minutes: not over" none "$(rep 10 ran $gh_linux 300)"
expect "each label is judged on its own" "over:$vendor_windows" "$(rep 10 ran $vendor_linux 590)" "$(rep 10 ran $vendor_windows 610)"

expect "slow starts before the window aren't counted" none "$(rep 10 ran $vendor_linux 3000 420)" "$(rep 10 ran $vendor_linux 30 60)"
if row $vendor_linux | grep -qF '| 10 | 30 s |'; then ok; else bad "only the jobs that started in the window are counted"; row $vendor_linux >&2; fi

expect "a job waiting 31 minutes, with nothing started on its label: stuck" "stuck:$vendor_windows" "$(waiting $vendor_windows 1860 probe)"
if grep -qF -- "- \`probe\` (\`ci\`, run 2) on \`$vendor_windows\`: 31 min so far" "$tmp/out"; then ok; else bad "a stuck job is listed with its run and its wait"; fi
expect "a job waiting 29 minutes: not stuck yet" none "$(waiting $vendor_windows 1740)"
expect "a job waiting 31 minutes, while its label started another since: not stuck" none \
  "$(waiting $vendor_windows 1860)" "$(ran $vendor_windows 30 10)"
expect "a job waiting 31 minutes, its label's last start before it: stuck" "stuck:$vendor_windows" \
  "$(waiting $vendor_windows 1860)" "$(ran $vendor_windows 30 40)"
expect "a stuck label and an over label, sorted" "over:$vendor_linux stuck:$vendor_windows" "$(rep 5 ran $vendor_linux 3000)" "$(waiting $vendor_windows 1860)"
expect "jobs still waiting count toward the p95 with their wait so far" "over:$vendor_linux" "$(rep 5 waiting $vendor_linux 700)"

expect "jobs that never got a runner aren't counted" none "$(rep 20 ran $vendor_linux 30)" "$(rep 3 dropped $vendor_linux)"
if row $vendor_linux | grep -qF '| 20 | 30 s | 30 s | 30 s | 10 min | 3 | ok |'; then ok; else bad "the dropped jobs are counted apart, under no runner"; row $vendor_linux >&2; fi
if grep -qF 'Not counted: 3 jobs that never got a runner' "$tmp/out"; then ok; else bad "the report says what it didn't count"; fi
expect "a dropped job is neither waiting nor stuck" none "$(rep 5 dropped $vendor_linux 1)"
expect "a job dropped before the window isn't shown" none "$(rep 20 ran $vendor_linux 30)" "$(dropped $vendor_linux 420)"
if row $vendor_linux | grep -qF '| 10 min | 0 | ok |'; then ok; else bad "a job dropped before the window isn't under no runner"; fi
expect "skipped jobs never asked for a runner" none "$(rep 5 skipped $vendor_linux)"
if ! row $vendor_linux >/dev/null; then ok; else bad "skipped jobs make no row"; fi
expect "a job held for its environment's approval isn't waiting for a runner" none "$(rep 5 held $vendor_linux 3000)"

# The verdict depends on NOW alone: a later job doesn't exist yet, and one that started later was still waiting.
expect "a job created after now is left out" none "$(rep 10 ran $vendor_linux 30 -10)"
if ! row $vendor_linux >/dev/null; then ok; else bad "a job created after now makes no row"; fi
expect "a job that started after now was waiting at now" "stuck:$vendor_windows" "$(ran $vendor_windows 4000 -10)"

# A label outside the policy (a probe, a spike) is judged with its fleet's and OS's limit, if there is one.
expect "a label outside the policy: its runner group says its fleet" over:other-label \
  "$(rep 5 ran other-label 3000 | jq -c '.runner_group_name = "vendor"')"
if row other-label | grep -qF '| vendor | linux | – | 5 |'; then ok; else bad "an unknown label: fleet from its group, OS from its name, no class"; row other-label >&2; fi
expect "a label no runner serves is stuck, limit or not" stuck:vendor-macos-26 "$(waiting vendor-macos-26 7200)"
if row vendor-macos-26 | grep -qF '| unknown | macos |' && row vendor-macos-26 | grep -qF '| no limit |'; then ok; else bad "a label in no fleet, with no runner: fleet unknown, its OS from its name, no limit"; row vendor-macos-26 >&2; fi
expect "slow starts on a label in no fleet: no limit to be over" none "$(rep 10 ran someone-elses 3000)"
expect "a GitHub-hosted label outside the policy has GitHub's limit" over:ubuntu-22.04 "$(rep 5 ran ubuntu-22.04 301)"
if row ubuntu-22.04 | grep -qF '| github | linux | – | 5 |'; then ok; else bad "a GitHub-shaped label is github's, with no class"; row ubuntu-22.04 >&2; fi

# A waiting job has no runner group to say its fleet, and may come first: the jobs that ran still give the row its limit.
expect "a waiting job first doesn't hide its label's limit" over:other-label \
  "$(waiting other-label 60)" "$(rep 5 ran other-label 3000 | jq -c '.runner_group_name = "vendor"')"
expect "a label in another case is the policy's label, with its limit" over:ubuntu-24.04 \
  "$(waiting Ubuntu-24.04 60)" "$(rep 3 ran Ubuntu-24.04 3000)" "$(rep 2 ran ubuntu-24.04 3000)"
if [ "$(grep -ci 'ubuntu-24.04.* | github | linux' "$tmp/out")" = 1 ]; then ok; else bad "both spellings share one row"; cat "$tmp/out" >&2; fi

# A name in the report can't break its table or its code spans, or start a line, such as a marker line.
expect "names from the API can't break the report" "stuck:a_b" \
  "$(waiting 'a|b' 1860 $'x`y|z\nw' | jq -c '.workflow_name = "\n<!-- queue-time: none -->"')"
# shellcheck disable=SC2016 # literal backticks: the made-safe names
if grep -qF -- "- \`x'y'z w\` (\` <!-- queue-time: none -->\`, run 2) on \`a'b\`" "$tmp/out"; then ok; else bad "a backtick, pipe or newline in a name is replaced"; cat "$tmp/out" >&2; fi
if [ "$(grep -c '^<!-- queue-time: ' "$tmp/out")" = 1 ]; then ok; else bad "a name can't add a marker line"; fi
# The report is printed in the run's log too, where the runner reads ##[command] anywhere in a line.
expect "a job named like a workflow command is still reported" "stuck:$vendor_windows" "$(waiting $vendor_windows 1860 '##[stop-commands]zzz')"
if grep -qF '## [stop-commands]zzz' "$tmp/out" && ! grep -qF '##[' "$tmp/out"; then ok; else bad "and its ##[ never reaches the log whole"; cat "$tmp/out" >&2; fi
# A label with a space or a tab in it is one finding in the marker, so it can't pass for two (a planted marker would
# silence a real finding's comment).
expect "a label can't pass for two findings in the marker" "stuck:a_stuck:$vendor_windows" "$(waiting $'a\tstuck:'"$vendor_windows" 1860)"
expect "nor with a space" "stuck:a_stuck:$vendor_windows" "$(waiting "a stuck:$vendor_windows" 1860)"

# The report's size is bounded whatever the API returns: an issue body holds 65,536 characters. 400 labels of 120
# characters, each with 2 stuck jobs whose names are 120 characters too.
many="$tmp/many.json"
jq -n --argjson now "$now" '
  ("x" * 110) as $pad
  | [range(400) as $i | range(2) as $j
     | {name: "\($pad)-\($i)-\($j)", workflow_name: $pad, run_id: $i, run_attempt: 1, status: "queued", conclusion: null,
        labels: ["\($pad)-\($i)"], runner_name: "", runner_group_name: "", created_at: ($now - 3600 | todate),
        started_at: null, completed_at: null}]' >"$many"
judge "$many"
size="$(grep -v '^::warning::' "$tmp/out" | wc -c)"
if [ "$rc" = 0 ] && [ "$size" -lt 30000 ]; then ok; else bad "400 stuck labels: a report under 30,000 characters (got $size, exit $rc)"; fi
if [ "$(grep -c '^::warning::' "$tmp/out")" = 20 ]; then ok; else bad "at most 20 warnings on the run"; fi
if [ "$(grep -c "^| \`x" "$tmp/out")" = 50 ] && grep -qF 'And 350 more labels, not shown (350 of them over their limit or stuck).' "$tmp/out"; then ok; else bad "at most 50 label rows, and a count of the rest"; fi
if [ "$(grep -c '^- `x' "$tmp/out")" = 20 ] && grep -qxF -- '- and 780 more' "$tmp/out"; then ok; else bad "at most 20 stuck jobs listed, and a count of the rest"; fi
if [ "$(findings | wc -w)" = 51 ] && findings | grep -qE ' \+350$'; then ok; else bad "the marker holds the first 50 findings and a count of the rest"; fi
# Rows with a finding come first, so the cap never hides one behind quiet labels.
judge "$(jobs_file "$(rep 20 ran aaa-label 30 | jq -c '.runner_group_name = "vendor"')" "$(rep 5 ran zzz-label 3000 | jq -c '.runner_group_name = "vendor"')")"
# shellcheck disable=SC2016 # literal backticks: Markdown code spans
if [ "$(grep -m1 '^| `' "$tmp/out" | grep -oE '`[a-z-]+`')" = '`zzz-label`' ]; then ok; else bad "the rows with a finding come first"; cat "$tmp/out" >&2; fi

expect "no job at all: nothing to report" none ""
if grep -qF 'No job started, waited or was dropped in the window.' "$tmp/out"; then ok; else bad "an empty window says so"; fi

# --- Part 2: bad input ----------------------------------------------------------------------------------------
empty="$(jobs_file "")"
# refused <name> [env...]: exit 2
refused() {
  local name=$1
  shift
  judge "$empty" "$@"
  if [ "$rc" = 2 ]; then ok; else bad "$name: exit $rc, want 2"; cat "$tmp/out" >&2; fi
}
refused "an unknown REPORT" REPORT=everything
refused "NOW not a number" NOW=yesterday
refused "no GH_REPO" GH_REPO=
refused "GH_REPO not owner/name" GH_REPO='o/r; rm -rf /'
refused "a missing limits file" QUEUE_TIME_CONFIG="$tmp/nothing.yaml"
# limits <name> <yaml>: a limits file the check must refuse
limits() {
  printf '%s\n' "$2" >"$tmp/bad.yaml"
  refused "$1" QUEUE_TIME_CONFIG="$tmp/bad.yaml"
}
limits "a fleet and OS of the policy with no limit" "$(sed '/vendor:/s/, windows: 10//' "$cfg")"
if grep -qF 'vendor.windows' "$tmp/out"; then ok; else bad "the refusal names the fleet and OS with no limit"; fi
limits "min_jobs 0" "$(sed 's/^min_jobs: 5/min_jobs: 0/' "$cfg")"
limits "no max_runs" "$(sed '/^max_runs:/d' "$cfg")"
limits "window_hours not whole" "$(sed 's/^window_hours: 6/window_hours: 1.5/' "$cfg")"
limits "stuck_minutes a string" "$(sed 's/^stuck_minutes: 30/stuck_minutes: half an hour/' "$cfg")"
limits "a limit of 0" "$(sed 's/linux: 5,/linux: 0,/' "$cfg")"
limits "two YAML documents" "$(cat "$cfg"; printf -- '---\nwindow_hours: 1\n')"
limits "a list, not a map" "- window_hours: 6"
printf 'classes: {}\n' >"$tmp/nofleets.yaml"
refused "a policy with no fleets" RUNNER_POLICY="$tmp/nofleets.yaml"
for input in '{}' '[{"status":"queued"}]' '[1]' 'not json'; do
  printf '%s' "$input" >"$tmp/badjobs.json"
  refused "jobs [$input]" JOBS_FILE="$tmp/badjobs.json"
done

# The limits and policy that ship: they load, and every fleet and OS of the policy has a limit.
judge "$empty" QUEUE_TIME_CONFIG="$here/queue-time.yaml" RUNNER_POLICY="$here/runner-policy.yaml"
if [ "$rc" = 0 ] && [ "$(findings)" = none ]; then ok; else bad "the shipped limits cover the shipped policy (exit $rc)"; cat "$tmp/out" >&2; fi

# With the shipped files, a job still waiting on a label of the fleet that left the policy (a re-run of an old run,
# ADR 0184) is reported: nothing will ever start it.
judge "$(jobs_file "$(waiting incredibuild-ubuntu-2404 1860)" "$(rep 5 ran ubuntu-24.04 3)")" \
  QUEUE_TIME_CONFIG="$here/queue-time.yaml" RUNNER_POLICY="$here/runner-policy.yaml"
if [ "$rc" = 0 ] && [ "$(findings)" = stuck:incredibuild-ubuntu-2404 ]; then ok; else bad "a job waiting on a label of the fleet that left is stuck (exit $rc)"; cat "$tmp/out" >&2; fi

# --- Part 3: the issue, against a fake gh ---------------------------------------------------------------------
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
# The fake gh: logs each call; answers issue list with $FAKE_ISSUES; keeps the body of a create or comment; answers
# api calls from $FAKE_* JSON through the call's --jq, as gh does.
printf '%s\n' "$*" >>"$FAKE_DIR/calls"
case "$1 $2" in
  "issue list") printf '%s\n' "${FAKE_ISSUES:-[]}" ;;
  "issue create" | "issue comment")
    while [ "$#" -gt 0 ]; do
      if [ "$1" = --body-file ]; then cp "$2" "$FAKE_DIR/body"; fi
      shift
    done
    [ "${FAKE_WRITE_FAILS:-}" != 1 ] || exit 1
    ;;
  api\ *)
    shift
    path=
    filter=.
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --jq) filter=$2; shift ;;
        -*) ;;
        *) path=$1 ;;
      esac
      shift
    done
    [ "${FAKE_API_FAILS:-}" != 1 ] || exit 1
    case "$path" in *"${FAKE_API_FAILS_ON:-@none@}"*) exit 1 ;; esac
    case "$path" in
      */issues/*/comments*) data=${FAKE_COMMENTS:-[]} ;;
      */issues/*) data=${FAKE_ISSUE:-'{"body":""}'} ;;
      */actions/runs/*/jobs*) data=${FAKE_JOBS:-'{"jobs":[]}'} ;;
      */actions/runs\?created=*) data=${FAKE_RUNS:-'{"workflow_runs":[]}'} ;;
      */actions/runs\?status=*) data=${FAKE_ACTIVE_RUNS:-'{"workflow_runs":[]}'} ;;
      *) echo "fake gh: unexpected api path: $path" >&2; exit 3 ;;
    esac
    printf '%s' "$data" | jq -r "$filter"
    ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 3 ;;
esac
EOF
chmod +x "$tmp/bin/gh"

# report <jobs file> [env...]: the check with REPORT=issue and the fake gh; calls and body in $tmp/gh
report() {
  local f=$1
  shift
  rm -rf "$tmp/gh" && mkdir "$tmp/gh"
  judge "$f" PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/gh" REPORT=issue RUN_URL=https://github.com/o/r/actions/runs/42 "$@"
  touch "$tmp/gh/calls" "$tmp/gh/body"
}
called() { grep -qE "$1" "$tmp/gh/calls"; }
said() { grep -qF -- "$1" "$tmp/gh/body"; }
title='ci: runner queue time over its limit'
# comments <login> <body>...: an issue's comments, as the API lists them
comments() {
  local out='[]'
  while [ "$#" -gt 0 ]; do
    out="$(jq -c --arg u "$1" --arg b "$2" '. + [{user: {login: $u}, body: $b}]' <<<"$out")"
    shift 2
  done
  printf '%s' "$out"
}
over="$(jobs_file "$(rep 5 ran $vendor_linux 3000)")"
calm="$(jobs_file "$(rep 5 ran $vendor_linux 30)")"
over_marker="<!-- queue-time: over:$vendor_linux -->"
open7='[{"number":7,"title":"ci: runner queue time over its limit"}]'

report "$calm"
if [ "$rc" = 0 ] && called '^issue list .*--state open .*--app github-actions' && ! called '^issue (create|comment)'; then ok; else bad "nothing over and no issue open: no issue (exit $rc)"; cat "$tmp/gh/calls" >&2; fi

report "$over"
if [ "$rc" = 0 ] && called "^issue create .*--title $title" && ! called '^issue comment'; then ok; else bad "over, no issue open: one is opened (exit $rc)"; cat "$tmp/out" "$tmp/gh/calls" >&2; fi
if said "$over_marker" && said 'docs/runbooks/ci-runner-fallback.md' && said 'RUNNER_FLEET' && said 'https://github.com/o/r/actions/runs/42'; then ok; else bad "the new issue has the report, its marker, the run and what to do"; fi

report "$over" FAKE_ISSUES="$open7" FAKE_COMMENTS="$(comments 'github-actions[bot]' $'report\n<!-- queue-time: none -->')"
if [ "$rc" = 0 ] && called '^issue comment 7 ' && ! called '^issue create' && said "$over_marker"; then ok; else bad "findings that changed: a comment on the open issue (exit $rc)"; cat "$tmp/gh/calls" >&2; fi

report "$over" FAKE_ISSUES="$open7" FAKE_COMMENTS="$(comments 'github-actions[bot]' $'report\n'"$over_marker")"
if [ "$rc" = 0 ] && ! called '^issue (create|comment)'; then ok; else bad "the same findings as the last report: no comment (exit $rc)"; fi

report "$over" FAKE_ISSUES="$open7" FAKE_COMMENTS="$(comments 'github-actions[bot]' $'report\r\n'"$over_marker"$'\r\n')"
if [ "$rc" = 0 ] && ! called '^issue comment'; then ok; else bad "a comment with CRLF line ends is read the same"; fi

report "$over" FAKE_ISSUES="$open7" FAKE_ISSUE="$(jq -nc --arg b $'intro\n'"$over_marker" '{body: $b}')"
if [ "$rc" = 0 ] && ! called '^issue comment'; then ok; else bad "no comment yet: the issue's own report is the last one"; fi

report "$over" FAKE_ISSUES="$open7" FAKE_COMMENTS="$(comments 'github-actions[bot]' "$over_marker" 'someone' '<!-- queue-time: none -->')"
if [ "$rc" = 0 ] && ! called '^issue comment'; then ok; else bad "only this workflow's comments count, not someone else's"; fi

report "$over" FAKE_ISSUES="$open7" FAKE_COMMENTS="$(comments 'github-actions[bot]' "$over_marker" 'github-actions[bot]' '<!-- queue-time: none -->')"
if called '^issue comment 7 '; then ok; else bad "the latest of this workflow's comments is the last report"; fi

report "$calm" FAKE_ISSUES="$open7" FAKE_COMMENTS="$(comments 'github-actions[bot]' "$over_marker")"
if [ "$rc" = 0 ] && called '^issue comment 7 ' && said 'back under its limit' && said '<!-- queue-time: none -->'; then ok; else bad "the findings cleared: one comment says so (exit $rc)"; cat "$tmp/gh/body" >&2; fi

report "$calm" FAKE_ISSUES="$open7" FAKE_COMMENTS="$(comments 'github-actions[bot]' '<!-- queue-time: none -->')"
if [ "$rc" = 0 ] && ! called '^issue comment'; then ok; else bad "still clear: no second comment"; fi

report "$over" FAKE_ISSUES='[{"number":9,"title":"ci: runner queue time over its limit"},{"number":4,"title":"ci: runner queue time over its limit"}]'
if called '^issue comment 4 '; then ok; else bad "two open issues with the title: the oldest gets the comment"; fi

report "$over" FAKE_ISSUES='[{"number":5,"title":"ci: runner queue time over its limit (old)"}]'
if called '^issue create' && ! called '^issue comment'; then ok; else bad "an issue whose title only starts the same: a new issue"; fi

report "$over" FAKE_ISSUES="$open7" FAKE_API_FAILS=1
if [ "$rc" = 0 ] && called '^issue comment 7 '; then ok; else bad "the last report can't be read: comment rather than miss one (exit $rc)"; fi

report "$over" FAKE_WRITE_FAILS=1
if [ "$rc" = 1 ]; then ok; else bad "the issue couldn't be written: exit 1 (exit $rc)"; fi

report "$over" GH_REPO='o/r --title x'
if [ "$rc" = 2 ] && [ ! -s "$tmp/gh/calls" ]; then ok; else bad "a GH_REPO that isn't owner/name: exit 2 before any call"; fi

# --- Part 4: reading the jobs from the API --------------------------------------------------------------------
# fetch [env...]: the check with no JOBS_FILE, reading the fake API
fetch() {
  rm -rf "$tmp/gh" && mkdir "$tmp/gh"
  rc=0
  env GH_REPO=o/r NOW="$now" QUEUE_TIME_CONFIG="$cfg" RUNNER_POLICY="$pol" REPORT=print PATH="$tmp/bin:$PATH" \
    FAKE_DIR="$tmp/gh" "$@" bash "$script" >"$tmp/out" 2>&1 || rc=$?
  touch "$tmp/gh/calls"
}
fetch FAKE_RUNS='{"workflow_runs":[{"id":11},{"id":12},{"id":13,"conclusion":"action_required"}]}' \
  FAKE_ACTIVE_RUNS='{"workflow_runs":[{"id":12}]}' FAKE_JOBS="$(jq -c '{jobs: .}' "$over")"
if [ "$rc" = 0 ] && [ "$(findings)" = "over:$vendor_linux" ]; then ok; else bad "the jobs read from the API are judged (exit $rc)"; cat "$tmp/out" >&2; fi
if called '^api --paginate repos/o/r/actions/runs\?created=%3E%3D2026-12-10T06:00:00Z&per_page=100 '; then ok; else bad "the runs created in the window are listed"; cat "$tmp/gh/calls" >&2; fi
if called '^api --paginate repos/o/r/actions/runs\?status=queued&' && called '^api --paginate repos/o/r/actions/runs\?status=in_progress&'; then ok; else bad "the runs still waiting or running are listed, whatever their age"; fi
if [ "$(grep -c '/jobs?filter=all&per_page=100 ' "$tmp/gh/calls")" = 2 ]; then ok; else bad "each run's jobs are read once, every attempt (filter=all)"; cat "$tmp/gh/calls" >&2; fi
if ! called '/13/jobs'; then ok; else bad "a run waiting for a maintainer's approval has no jobs: it isn't read"; fi
if row $vendor_linux | grep -qF '| 10 |'; then ok; else bad "both runs' jobs are counted"; fi
if ! grep -qF 'Left out:' "$tmp/out"; then ok; else bad "nothing past max_runs: nothing left out"; fi
fetch FAKE_API_FAILS=1
if [ "$rc" = 1 ]; then ok; else bad "the runs can't be listed: exit 1 (exit $rc)"; fi
fetch FAKE_RUNS='{"workflow_runs":[{"id":11}]}' FAKE_API_FAILS_ON='created='
if [ "$rc" = 1 ]; then ok; else bad "the window's runs can't be listed, though the others can: exit 1 (exit $rc)"; fi
fetch FAKE_RUNS='{"workflow_runs":[{"id":11}]}' FAKE_API_FAILS_ON='status=in_progress'
if [ "$rc" = 1 ]; then ok; else bad "the running runs can't be listed: exit 1 (exit $rc)"; fi

# Past max_runs: the runs still waiting or running first, then the newest of the window; the report says what's out.
sed 's/^max_runs: 300/max_runs: 3/' "$cfg" >"$tmp/cap.yaml"
fetch QUEUE_TIME_CONFIG="$tmp/cap.yaml" FAKE_RUNS='{"workflow_runs":[{"id":21},{"id":22},{"id":23},{"id":24}]}' \
  FAKE_ACTIVE_RUNS='{"workflow_runs":[{"id":5},{"id":22}]}'
if [ "$rc" = 0 ] && [ "$(grep -oE '/[0-9]+/jobs' "$tmp/gh/calls" | sort | tr '\n' ' ')" = '/22/jobs /24/jobs /5/jobs ' ]; then ok; else bad "max_runs 3: runs 5 and 22 (waiting or running) and 24 (the newest) are read"; cat "$tmp/gh/calls" >&2; fi
# shellcheck disable=SC2016 # literal backticks: a Markdown code span
if grep -qF 'Left out: the jobs of 2 runs, the oldest of the window, past `max_runs`.' "$tmp/out"; then ok; else bad "the report says how many runs were left out"; cat "$tmp/out" >&2; fi
sed 's/^max_runs: 300/max_runs: 1/' "$cfg" >"$tmp/cap.yaml"
fetch QUEUE_TIME_CONFIG="$tmp/cap.yaml" FAKE_ACTIVE_RUNS='{"workflow_runs":[{"id":5},{"id":6}]}'
if [ "$(grep -oE '/[0-9]+/jobs' "$tmp/gh/calls" | tr '\n' ' ')" = '/6/jobs ' ]; then ok; else bad "more waiting runs than max_runs: the newest of them"; cat "$tmp/gh/calls" >&2; fi
# The first run's, not the last's: a loop's status is its last command's, so only a failure before the last one
# shows whether each read is checked.
fetch FAKE_RUNS='{"workflow_runs":[{"id":11},{"id":12}]}' FAKE_API_FAILS_ON='/11/jobs'
if [ "$rc" = 1 ]; then ok; else bad "one run's jobs can't be read: exit 1, not a partial verdict (exit $rc)"; fi

# --- Part 5: the workflow -------------------------------------------------------------------------------------
w() { yq -o=json -I0 "$1" "$workflow"; }
if [ "$(w '.permissions')" = '{}' ]; then ok; else bad "the workflow grants nothing by default"; fi
# shellcheck disable=SC2016 # matched literally
if [ "$(yq '.jobs.report.if' "$workflow")" = "github.ref == 'refs/heads/main' && !inputs.dry-run" ]; then ok; else bad "only main's code writes the issue, and not in a dry run"; fi
if [ "$(w '.jobs.report.permissions')" = '{"contents":"read","actions":"read","issues":"write"}' ]; then ok; else bad "report: read the code and the jobs, write issues, nothing else"; fi
if [ "$(yq '.jobs.print.if' "$workflow")" = "github.ref != 'refs/heads/main' || inputs.dry-run" ]; then ok; else bad "print runs wherever report doesn't"; fi
if [ "$(w '.jobs.print.permissions')" = '{"contents":"read","actions":"read"}' ]; then ok; else bad "print can't write issues"; fi
for j in report print; do
  # shellcheck disable=SC2016 # matched literally
  if [ "$(yq ".jobs.$j.\"runs-on\"" "$workflow")" = '${{ fromJSON(needs.runners.outputs.labels).gate.linux }}' ]; then ok; else bad "$j runs on the gate class"; fi
  if [ "$(yq "[.jobs.$j.steps[] | select(.run)] | .[-1].run" "$workflow")" = 'bash ci/queue-time.sh' ]; then ok; else bad "$j runs ci/queue-time.sh"; fi
done
if [ "$(yq '[.jobs.report.steps[] | select(.run)] | .[-1].env.REPORT' "$workflow")" = issue ] &&
  [ "$(yq '[.jobs.print.steps[] | select(.run)] | .[-1].env.REPORT' "$workflow")" = print ]; then
  ok
else
  bad "report writes the issue, print prints"
fi
# The gate class never leaves GitHub-hosted runners, whatever RUNNER_FLEET says: the check can't wait in the queue
# of the fleet it watches.
if yq -e '.github_only | any_c(. == "gate")' "$here/runner-policy.yaml" >/dev/null; then ok; else bad "gate is in the policy's github_only"; fi
if [ "$(w '[.on.pull_request.paths[] | select(. == "ci/queue-time.sh" or . == "ci/queue-time.yaml")] | length')" = 2 ]; then ok; else bad "a pull request that changes the check runs it"; fi
if [ "$(w '.on.schedule | length')" = 1 ]; then ok; else bad "the workflow runs on a schedule"; fi

echo "queue-time tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

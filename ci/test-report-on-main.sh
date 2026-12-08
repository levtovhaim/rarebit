#!/usr/bin/env bash
# Tests for ci/run-jobs.sh and ci/report-on-main.sh, and the report-on-main job in ci.yml (ADR 0132), run by make
# check (the ci-tests hook). gh is a fake here: nothing reaches GitHub.
#   Part 1: run-jobs.sh tells a failed job from a macOS leg GitHub dropped, on job lists shaped like the API's.
#   Part 2: report-on-main.sh opens one issue, or comments on the open one, and what the report says.
#   Part 3: the job in ci.yml runs on every red ci-ok on main, after it.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
jobs_script="$here/run-jobs.sh"
report="$here/report-on-main.sh"
ci="$here/../.github/workflows/ci.yml"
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
  command -v "$tool" >/dev/null || { echo "test-report-on-main.sh: needs $tool (mise install)" >&2; exit 2; }
done

# job <name> <conclusion> <label> [runner id] [steps]: one job as the API lists it. A runner id of 0 and no steps
# is a job that never got a runner; a conclusion of "-" is a job still running.
job() {
  local name=$1 conclusion=$2 label=$3 runner=${4:-1000}
  local steps=${5:-'[{"name":"Set up job","conclusion":"success"}]'}
  jq -nc --arg n "$name" --arg c "$conclusion" --arg l "$label" --argjson r "$runner" --argjson s "$steps" \
    '{name: $n, status: (if $c == "-" then "in_progress" else "completed" end), conclusion: (if $c == "-" then null else $c end),
      labels: [$l], runner_id: $r, runner_name: (if $r == 0 then "" else "GitHub Actions \($r)" end), steps: $s}'
}
# jobs <job JSON>...: a run's job list, in a file; prints its path
jobs() {
  local f
  f="$(mktemp "$tmp/jobs.XXXXXX")"
  printf '%s\n' "$@" | jq -s . >"$f"
  printf '%s' "$f"
}
failed_step='[{"name":"Set up job","conclusion":"success"},{"name":"make deploy","conclusion":"failure"}]'
green_linux="$(job 'native (linux) / native linux' success ubuntu-24.04)"
dropped_mac="$(job 'native (macos) / native macos' cancelled macos-26 0 '[]')"
red_ci_ok="$(job ci-ok failure ubuntu-24.04 1001 '[{"name":"Decide","conclusion":"failure"}]')"

# expect <name> <want> <mode> <jobs file>: run-jobs.sh's output for a mode
expect() {
  local name=$1 want=$2 got
  got="$(bash "$jobs_script" "$3" "$4" 2>&1)"
  if [ "$got" = "$want" ]; then ok; else bad "$name: got [$got], want [$want]"; fi
}

# --- Part 1: run-jobs.sh --------------------------------------------------------------------------------------
f="$(jobs "$green_linux" "$dropped_mac" "$red_ci_ok")"
expect "a dropped macOS leg is a dropped check" '["native"]' dropped-checks "$f"
expect "a dropped macOS leg isn't a failure" $'ci-ok\tfailure\tDecide' failed "$f"
expect "a dropped macOS leg is listed as dropped" 'native (macos) / native macos' dropped "$f"

f="$(jobs "$green_linux" "$(job 'native (macos) / native macos' failure macos-26 1002 "$failed_step")")"
expect "a macOS leg that ran and failed is a failure" $'native (macos) / native macos\tfailure\tmake deploy' failed "$f"
expect "a macOS leg that ran and failed isn't a drop" '[]' dropped-checks "$f"

f="$(jobs "$(job 'native (macos) / native macos' cancelled macos-26 1003)")"
expect "a macOS leg cancelled on its runner (a timeout) is a failure" $'native (macos) / native macos\tcancelled\t' failed "$f"
expect "a macOS leg cancelled on its runner isn't a drop" '' dropped "$f"

f="$(jobs "$(job 'native (macos) / native macos' cancelled macos-26 0 "$failed_step")")"
expect "a macOS leg with steps but no runner id isn't a drop" '[]' dropped-checks "$f"

f="$(jobs "$(job 'native (macos) / native macos' cancelled macos-26 1006 '[]')")"
expect "a macOS leg that got a runner, then was cancelled before a step, isn't a drop" '[]' dropped-checks "$f"

f="$(jobs "$(job 'native (windows) / native windows' cancelled windows-2022 0 '[]')")"
expect "a cancelled leg on another OS is a failure, even with no runner" '[]' dropped-checks "$f"
expect "a cancelled leg on another OS is reported" $'native (windows) / native windows\tcancelled\t' failed "$f"

f="$(jobs "$(job 'native (linux) / native linux' failure ubuntu-24.04 1004 "$failed_step")" "$dropped_mac")"
expect "dropped macOS, failed Linux: the check isn't a drop" '[]' dropped-checks "$f"
expect "dropped macOS, failed Linux: Linux is the failure" $'native (linux) / native linux\tfailure\tmake deploy' failed "$f"
expect "dropped macOS, failed Linux: macOS is still listed as dropped" 'native (macos) / native macos' dropped "$f"

# The API may still show a leg as running when the list is read: it may yet fail, so the check isn't a drop yet.
f="$(jobs "$(job 'native (linux) / native linux' - ubuntu-24.04)" "$dropped_mac")"
expect "dropped macOS, Linux still running: the check isn't a drop" '[]' dropped-checks "$f"

f="$(jobs "$dropped_mac" "$(job 'e2e-fake (macos) / e2e-fake macos' cancelled macos-26 0 '[]')" \
  "$(job 'deploy / make deploy' timed_out ubuntu-24.04)" "$(job 'web / make web' skipped ubuntu-24.04)" \
  "$(job 'report a failure on main' - ubuntu-24.04)")"
expect "two checks dropped at once" '["e2e-fake","native"]' dropped-checks "$f"
expect "a timed-out job is a failure; skipped and running ones aren't" $'deploy / make deploy\ttimed_out\t' failed "$f"

f="$(jobs "$(job $'two\tline\nname' failure ubuntu-24.04)")"
expect "a name with a tab or a newline stays on one line" $'two line name\tfailure\t' failed "$f"

for input in '{}' '[]' '[{"name":"x"}]' 'not json'; do
  printf '%s' "$input" >"$tmp/bad.json"
  rc=0
  bash "$jobs_script" failed "$tmp/bad.json" >/dev/null 2>&1 || rc=$?
  if [ "$rc" = 2 ]; then ok; else bad "input [$input]: exit $rc, want 2"; fi
done
rc=0
bash "$jobs_script" everything "$(jobs "$green_linux")" >/dev/null 2>&1 || rc=$?
if [ "$rc" = 2 ]; then ok; else bad "an unknown mode: exit $rc, want 2"; fi
rc=0
bash "$jobs_script" failed "$tmp/missing.json" >/dev/null 2>&1 || rc=$?
if [ "$rc" = 2 ]; then ok; else bad "a missing jobs file: exit $rc, want 2"; fi

# --- Part 2: report-on-main.sh, against a fake gh ---------------------------------------------------------------
mkdir -p "$tmp/bin"
cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
# The fake gh: logs each call, answers issue list with $FAKE_ISSUES, keeps the body of a create or comment.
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
  *) echo "fake gh: unexpected call: $*" >&2; exit 3 ;;
esac
EOF
chmod +x "$tmp/bin/gh"

# run_report <jobs file> [env...]: runs the report with the fake gh; leaves calls and body in $tmp/gh
run_report() {
  local f=$1
  shift
  rm -rf "$tmp/gh" && mkdir "$tmp/gh"
  rc=0
  env PATH="$tmp/bin:$PATH" FAKE_DIR="$tmp/gh" GH_REPO=o/r RUN_ID=42 RUN_ATTEMPT=1 SHA=0123456789abcdef \
    RUN_URL=https://github.com/o/r/actions/runs/42/attempts/1 JOBS_FILE="$f" "$@" bash "$report" >"$tmp/out" 2>&1 || rc=$?
  touch "$tmp/gh/calls" "$tmp/gh/body"
}
called() { grep -qE "$1" "$tmp/gh/calls"; }
said() { grep -qF -- "$1" "$tmp/gh/body"; }

deploy_failed="$(job 'deploy / make deploy' failure ubuntu-24.04 1005 "$failed_step")"
title='ci: a check failed on main'

run_report "$(jobs "$deploy_failed" "$red_ci_ok" "$green_linux")"
if [ "$rc" = 0 ] && called "^issue create .*--title $title" && ! called '^issue comment'; then ok; else bad "no open issue: one is created (exit $rc)"; cat "$tmp/out" "$tmp/gh/calls" >&2; fi
if called '^issue list .*--state open .*--app github-actions'; then ok; else bad "the open issue is looked for among this workflow's own"; fi
if said '| deploy / make deploy | failure | make deploy |'; then ok; else bad "the report names the failed job, its result and its step"; fi
if said 'https://github.com/o/r/actions/runs/42/attempts/1' && said 'at 0123456'; then ok; else bad "the report links the run and names the commit"; fi
if ! said '| ci-ok |'; then ok; else bad "ci-ok isn't listed when another job failed"; fi
if said 'docs/runbooks/ci-checks.md'; then ok; else bad "a new issue points at the runbook"; fi
if ! said 'Not counted'; then ok; else bad "no dropped leg, no 'Not counted' list"; fi

run_report "$(jobs "$deploy_failed" "$red_ci_ok")" FAKE_ISSUES='[{"number":7,"title":"ci: a check failed on main"}]'
if [ "$rc" = 0 ] && called '^issue comment 7 ' && ! called '^issue create'; then ok; else bad "an open issue: a comment on it, no new one (exit $rc)"; fi
if said '| deploy / make deploy | failure | make deploy |' && ! said 'docs/runbooks'; then ok; else bad "the comment is the run's report alone"; fi

run_report "$(jobs "$deploy_failed")" FAKE_ISSUES='[{"number":9,"title":"ci: a check failed on main"},{"number":4,"title":"ci: a check failed on main"}]'
if called '^issue comment 4 '; then ok; else bad "two open issues with the title: the oldest gets the comment"; fi

run_report "$(jobs "$deploy_failed")" FAKE_ISSUES='[{"number":5,"title":"ci: a check failed on main (old)"}]'
if called '^issue create' && ! called '^issue comment'; then ok; else bad "an issue whose title only starts the same: a new issue"; fi

run_report "$(jobs "$deploy_failed" "$dropped_mac" "$red_ci_ok")"
if said 'Not counted' && said '- native (macos) / native macos' && ! said '| native (macos)'; then ok; else bad "a dropped leg is named apart, not as a failure"; cat "$tmp/gh/body" >&2; fi

run_report "$(jobs "$dropped_mac" "$red_ci_ok")"
if [ "$rc" = 0 ] && said '| ci-ok | failure | Decide |' && said 'Not counted'; then ok; else bad "only ci-ok red, with a drop: ci-ok is reported, the drop named apart"; fi

run_report "$(jobs "$green_linux" "$dropped_mac")"
if [ "$rc" = 0 ] && [ ! -s "$tmp/gh/calls" ]; then ok; else bad "nothing red but a drop: no issue at all (exit $rc)"; fi

# shellcheck disable=SC2016 # literal backticks: the name the report must escape
run_report "$(jobs "$(job 'a|b `c` / x' failure ubuntu-24.04)")"
# shellcheck disable=SC2016 # the same, escaped
if said '| a\|b \`c\` / x | failure |'; then ok; else bad "a pipe or a backtick in a name can't break the table"; cat "$tmp/gh/body" >&2; fi

run_report "$(jobs "$deploy_failed")" FAKE_WRITE_FAILS=1
if [ "$rc" != 0 ]; then ok; else bad "the issue couldn't be written: the job fails"; fi

run_report "$(jobs "$deploy_failed")" SHA='abc; rm -rf /'
if [ "$rc" = 2 ] && [ ! -s "$tmp/gh/calls" ]; then ok; else bad "a SHA that isn't a commit: exit 2 before any call (exit $rc)"; fi
run_report "$(jobs "$deploy_failed")" RUN_URL=
if [ "$rc" = 2 ]; then ok; else bad "no RUN_URL: exit 2 (exit $rc)"; fi

# --- Part 3: the job in ci.yml -----------------------------------------------------------------------------------
j='.jobs["report-on-main"]'
# shellcheck disable=SC2016 # matched literally
if [ "$(yq "$j.if" "$ci")" = "github.ref == 'refs/heads/main' && github.event_name == 'push' && !cancelled() && needs.ci-ok.result == 'failure'" ]; then
  ok
else
  bad "report-on-main runs on main whenever ci-ok failed, and not when the run was cancelled: $(yq "$j.if" "$ci")"
fi
if [ "$(yq -o=json -I0 "$j.needs" "$ci")" = '["runners","ci-ok"]' ]; then ok; else bad "report-on-main waits for ci-ok"; fi
if [ "$(yq -o=json -I0 "$j.permissions" "$ci")" = '{"contents":"read","actions":"read","issues":"write"}' ]; then ok; else bad "report-on-main: read the code and the jobs, write issues, nothing else"; fi
if [ "$(yq "[$j.steps[] | select(.run)] | .[-1].run" "$ci")" = 'bash ci/report-on-main.sh' ]; then ok; else bad "report-on-main runs ci/report-on-main.sh"; fi
if [ "$(yq '.jobs["ci-ok"].permissions.actions' "$ci")" = read ]; then ok; else bad "ci-ok reads the run's jobs, for the dropped legs"; fi
# shellcheck disable=SC2016 # matched literally
if [ "$(yq '.jobs["ci-ok"].steps[] | select(.name == "Decide") | .env.DROPPED' "$ci")" = '${{ steps.dropped.outputs.checks }}' ]; then
  ok
else
  bad "ci-ok's decision gets the dropped checks"
fi
# Main and manual runs only (the runs with a macOS leg), and not in a cancelled run, whose legs aren't drops.
if [ "$(yq '.jobs["ci-ok"].steps[] | select(.id == "dropped") | .if' "$ci")" = "(github.event_name == 'push' || github.event_name == 'workflow_dispatch') && !cancelled()" ]; then
  ok
else
  bad "ci-ok lists the dropped legs on main and manual runs only, and not when the run was cancelled"
fi
# GitHub's default run shell has no pipefail: a failed page of the jobs would pass a partial list.
if [ "$(yq '.jobs["ci-ok"].steps[] | select(.id == "dropped") | .shell' "$ci")" = bash ]; then
  ok
else
  bad "ci-ok lists the dropped legs with shell: bash (pipefail)"
fi

echo "report-on-main tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

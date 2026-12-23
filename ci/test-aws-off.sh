#!/usr/bin/env bash
# Tests that CI needs no AWS account while AWS is off (ADR 0186), run by make check (the ci-tests hook): unless
# the repository variable AWS_ENABLED is exactly true, no job takes an AWS role or calls AWS, and none fails, but
# for a teardown that someone started.
#
#   1. Every job in .github/workflows that needs AWS starts with a step that decides ("when", reading
#      vars.AWS_ENABLED), and every later step waits for its yes.
#   2. That step, run here as GitHub would run it, says no to everything but true, and passes: a green job, so
#      ci-ok stays green and teardown.yml opens no issue.
#
# The checker runs on the real workflows, then on broken copies of them that it must flag.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
workflows="$here/../.github/workflows"
actions="$here/../.github/actions"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}
ok() { pass=$((pass + 1)); }

for tool in yq jq; do
  command -v "$tool" >/dev/null || { echo "test-aws-off.sh: needs $tool (mise install)" >&2; exit 2; }
done

# For each job that needs AWS, "checked <file>:<job>", then one line per problem. A job needs AWS when it takes a
# role, holds the account's ID, or runs the AWS CLI, Terragrunt or platform/env.sh. A step waits when its `if` has
# no || and one of its && terms is exactly steps.<id>.outputs.run == 'true', <id> being "when" or an earlier step
# that waits itself. The one step that needn't: deleting the token's folder.
read -r -d '' program <<'JQ'
def uncommented: gsub("(?m)^\\s*#.*$"; "");
def needs_aws: test("actions/aws-role|aws-actions/|secrets\\.RAREBIT_AWS_ACCOUNT_ID|(^|[^A-Za-z0-9_./-])aws +[a-z0-9-]+ |terragrunt (plan|apply|destroy|run|init|output|show)|(^|\n) *(bash )?platform/env\\.sh ");
.jobs // {} | to_entries[] | .key as $job | .value as $j | "\($file):\($job)" as $name
| select($j.steps != null)
| select([$j | .. | strings | uncommented] | any(needs_aws))
| "checked \($name)",
  (if $j.steps[0].id != "when" or $j.steps[0].env.AWS_ENABLED != "${{ vars.AWS_ENABLED }}"
   then "\($name): needs AWS, and its first step isn't one with the id when that reads vars.AWS_ENABLED" else empty end),
  (reduce $j.steps[1:][] as $s ({ids: ["when"], out: []};
     . as $st
     | ($s.if // "" | tostring | gsub("^\\s*\\$\\{\\{|\\}\\}\\s*$"; "")) as $if
     | [$if | split("&&")[] | gsub("^\\s+|\\s+$"; "")] as $terms
     | (($if | contains("||") | not)
        and ($st.ids | any("steps.\(.).outputs.run == 'true'" as $yes | $terms | any(. == $yes)))) as $waits
     | if $waits then (if $s.id then .ids += [$s.id] else . end)
       elif ($s.run // "" | gsub("\\s+$"; "")) == "rm -rf \"$RUNNER_TEMP/aws\"" then .
       else .out += ["\($name): the step \"\($s.name // $s.uses // "?")\" runs with AWS off"] end)
   | .out[])
JQ

# check <workflow files...>: what the checker prints for them
check() {
  local f
  for f in "$@"; do
    yq -o=json '.' "$f" | jq -r --arg file "$(basename "$f")" "$program" || echo "ERROR: couldn't read $f"
  done
}

# decide <workflow> <job> <AWS_ENABLED, or "unset"> [VAR=value...]: runs the job's first step with GitHub's
# bash options; prints "<exit status> <run output>", and leaves its log in $tmp/log
decide() {
  local file=$1 job=$2 on=$3 status=0
  shift 3
  yq -r ".jobs.\"$job\".steps[0].run" "$file" >"$tmp/step.sh"
  : >"$tmp/output"
  # An unset repository variable reaches the step as an empty string
  [ "$on" = unset ] && on=""
  env -i PATH="$PATH" GITHUB_OUTPUT="$tmp/output" AWS_ENABLED="$on" "$@" \
    bash --noprofile --norc -eo pipefail "$tmp/step.sh" >"$tmp/log" 2>&1 || status=$?
  echo "$status $(sed -n 's/^run=//p' "$tmp/output" | tr '\n' ' ' | sed 's/ $//')"
}
pr=(EVENT=pull_request FROM_FORK=false)
nightly=(EVENT=schedule KEEP_ALIVE_UNTIL="" FORCE="")
forced=(EVENT=workflow_dispatch KEEP_ALIVE_UNTIL="" FORCE=true)

# --- 1. The real workflows ----------------------------------------------------------------------------------
out="$(check "$workflows"/*.yml)"
# The image push takes a role until the images leave ECR (ADR 0185); then this exception goes.
problems="$(grep -vE '^checked |^_build-service\.yml:push: ' <<<"$out")"
if [ -z "$problems" ]; then ok; else bad "a job needs AWS while it's off:"$'\n'"$problems"; fi
# The jobs it must have looked at: a checker that reads nothing would pass everything.
for job in _tf-plan.yml:plan teardown.yml:teardown; do
  if grep -qxF "checked $job" <<<"$out"; then ok; else bad "the checker looked at $job, a job that needs AWS"; fi
done
# No other local action uses AWS: a job that called one would look harmless above.
others="$(grep -rlE 'aws-actions/|sts\.amazonaws\.com|(^|[^A-Za-z0-9_./-])aws +[a-z0-9-]+ ' "$actions" | grep -v '/aws-role/')"
if [ -z "$others" ]; then ok; else bad "a local action uses AWS: $others"; fi

# --- 2. The step that decides ---------------------------------------------------------------------------------
for on in unset false 0 1 yes TRUE True " true" "true " "true;"; do
  got="$(decide "$workflows/_tf-plan.yml" plan "$on" "${pr[@]}")"
  if [ "$got" = "0 false" ] && grep -q 'AWS is off' "$tmp/log"; then ok; else bad "the plan with AWS_ENABLED '$on': want a green no that says AWS is off, got '$got': $(cat "$tmp/log")"; fi
  got="$(decide "$workflows/teardown.yml" teardown "$on" "${nightly[@]}")"
  if [ "$got" = "0 false" ] && grep -q 'AWS is off' "$tmp/log"; then ok; else bad "the nightly teardown with AWS_ENABLED '$on': want a green no that says AWS is off, got '$got': $(cat "$tmp/log")"; fi
  # Started by prod's own CronJob, or by hand: something may be up, so it fails, which opens the issue. Still no role:
  # every later step waits for a yes.
  for force in false true; do
    got="$(decide "$workflows/teardown.yml" teardown "$on" EVENT=workflow_dispatch KEEP_ALIVE_UNTIL="" FORCE="$force")"
    if [ "$got" = "1 " ] && grep -q 'error::AWS is off.*prod may be up' "$tmp/log"; then ok; else bad "a teardown someone started, force $force, with AWS_ENABLED '$on': want a failure that says why, got '$got': $(cat "$tmp/log")"; fi
  done
done
got="$(decide "$workflows/_tf-plan.yml" plan true "${pr[@]}")"
if [ "$got" = "0 true" ]; then ok; else bad "the plan with AWS on: want yes, got '$got'"; fi
got="$(decide "$workflows/teardown.yml" teardown true "${forced[@]}")"
if [ "$got" = "0 true" ]; then ok; else bad "a forced teardown with AWS on: want yes, got '$got'"; fi
# What said no before still does
for event in "EVENT=push FROM_FORK=true" "EVENT=merge_group FROM_FORK=true" "EVENT=pull_request FROM_FORK=true"; do
  read -ra vars <<<"$event"
  got="$(decide "$workflows/_tf-plan.yml" plan true "${vars[@]}")"
  if [ "$got" = "0 false" ]; then ok; else bad "the plan with AWS on and $event: want no, got '$got'"; fi
done
got="$(decide "$workflows/teardown.yml" teardown true EVENT=schedule KEEP_ALIVE_UNTIL="$(date -u -d '+1 hour' +%Y-%m-%dT%H:%MZ)" FORCE=false)"
if [ "$got" = "0 false" ] && grep -q 'prod stays up' "$tmp/log"; then ok; else bad "the teardown before KEEP_ALIVE_UNTIL: want no, got '$got'"; fi

# A green teardown job opens no issue and a failed one does, and a green plan job is what ci-ok wants of a picked check
# (ci/test-ci-ok.sh): the comment job, which writes on the pull request, runs only after a plan.
got="$(yq -r '.jobs.report.if' "$workflows/teardown.yml")"
want="always() && (needs.teardown.result == 'failure' || needs.teardown.result == 'cancelled')"
if [ "$got" = "$want" ]; then ok; else bad "teardown.yml's report runs only after a failed or cancelled teardown, got: $got"; fi
got="$(yq -r '.jobs.comment.if' "$workflows/_tf-plan.yml")"
if [ "$got" = "needs.plan.outputs.planned == 'true'" ]; then ok; else bad "the plan comment runs only after a plan, got: $got"; fi

# --- 3. Controls: broken copies that must be caught -----------------------------------------------------------
# broken <name> <workflow> <sed expression>: the checker must flag the copy, and the sed must have changed it
broken() {
  local name=$1 file=$2 expression=$3 got
  sed -E "$expression" "$workflows/$file" >"$tmp/$file"
  if cmp -s "$workflows/$file" "$tmp/$file"; then bad "control '$name': the copy is unchanged"; return; fi
  got="$(check "$tmp/$file" | grep -v '^checked ')"
  if [ -n "$got" ] && ! grep -q '^ERROR' <<<"$got"; then ok; else bad "control '$name' isn't flagged: ${got:-nothing}"; fi
}
broken "the plan role with no condition" _tf-plan.yml '/name: Take the plan role/{n;d}'
broken "the teardown role with no condition" teardown.yml '/name: Take the teardown role/{n;d}'
broken "a condition with a way around" teardown.yml "s/^(        if: steps\.up\.outputs\.run == 'true')\$/\1 || github.event_name == 'schedule'/"
broken "a condition turned around" teardown.yml "s/^(        if: )steps\.up\.outputs\.run == 'true'\$/\1\"!(steps.up.outputs.run == 'true')\"/"
broken "a first step that doesn't read the variable" teardown.yml '/AWS_ENABLED: /d'

# flagged <name> <workflow yaml>: a job that needs AWS and doesn't ask
flagged() {
  local got
  printf '%s\n' "$2" >"$tmp/w.yml"
  got="$(check "$tmp/w.yml" | grep -v '^checked ')"
  if [ -n "$got" ] && ! grep -q '^ERROR' <<<"$got"; then ok; else bad "control '$1' isn't flagged"; fi
}
flagged "a new job that takes a role" "
on: push
jobs:
  j: {steps: [{uses: ./.github/actions/aws-role, with: {role: x}}]}"
flagged "a new job that calls the AWS CLI" "
on: push
jobs:
  j:
    steps:
      - run: |
          x=\"\$(aws s3 ls s3://b)\""
flagged "a new job that applies" "
on: push
jobs:
  j: {steps: [{run: terragrunt apply}]}"

# Off by default is the point: a step that only refuses an explicit false would say yes to an unset variable.
# shellcheck disable=SC2016 # the workflow's own text
sed -E 's/\[ "\$AWS_ENABLED" != true \]/[ "$AWS_ENABLED" = false ]/' "$workflows/teardown.yml" >"$tmp/open.yml"
got="$(decide "$tmp/open.yml" teardown unset "${forced[@]}")"
if [ "$got" = "0 true" ]; then ok; else bad "control 'on unless it says false': the broken step should say yes with the variable unset, got '$got'"; fi

echo "test-aws-off.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

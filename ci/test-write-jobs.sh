#!/usr/bin/env bash
# Tests that a job a pull request can run with write access runs only reviewed code, run by make check (the
# ci-tests hook). A pull request's workflow runs from its own commit, so in such a job a script from ci/ or a
# local action (uses: ./...) would run with the job's write token before anyone merged it. So each one:
#   - runs a ci/ script as the base's copy, `git show 'HEAD^1:ci/<script>' >"$RUNNER_TEMP/<script>"` (ci.yml's
#     preview, like ci-ok's promotion guard), never `bash ci/<script>` from the checkout, and no local action;
#   - or checks out only a reviewed commit (every checkout's ref is the base, github.event.pull_request.base.sha,
#     or the default branch, github.event.repository.default_branch), and then runs what it checked out.
# "A pull request can run": the workflow has pull_request or pull_request_target, or is reusable (workflow_call,
# which ci.yml calls on pull requests). "Write access": a permission other than id-token at write (an AWS role
# is a job's own matter: the plan job runs the pull request's Terraform on purpose, read-only), or a GitHub App
# token. A job whose `if` holds only on main (github.ref == 'refs/heads/main' && ..., no || outside parentheses)
# runs main's merged code and is skipped.
#
# The checker runs on the real workflows, and on small workflows below that it must flag, or must not.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
workflows="$here/../.github/workflows"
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
  command -v "$tool" >/dev/null || { echo "test-write-jobs.sh: needs $tool (mise install)" >&2; exit 2; }
done

# For each job it checks, "checked <file>:<job>", then one line per problem: "<file>:<job>: <what>"
read -r -d '' program <<'JQ'
def strip_parens: if test("\\([^()]*\\)") then gsub("\\([^()]*\\)"; "") | strip_parens else . end;
def main_only: (tostring | strip_parens) as $c
  | ($c | test("^\\s*github\\.ref == 'refs/heads/main'\\s*(&&|$)")) and ($c | test("\\|\\|") | not);
def triggers: (.on // {}) | if type == "string" then [.] elif type == "array" then . elif type == "object" then keys else [] end;
def trusted_ref: . == "${{ github.event.pull_request.base.sha }}" or . == "${{ github.event.repository.default_branch }}";
select(triggers | any(. == "pull_request" or . == "pull_request_target" or . == "workflow_call"))
| .jobs // {} | to_entries[] | .key as $job | .value as $j
| ($j.permissions // {}) as $p
| ($j.steps // []) as $steps
| select(($p == "write-all")
    or (($p | type) == "object" and ($p | to_entries | any(.key != "id-token" and .value == "write")))
    or ($steps | any((.uses // "") | startswith("actions/create-github-app-token@"))))
| select(($j.if // "") | main_only | not)
| ([$steps[] | select((.uses // "") | startswith("actions/checkout@"))]) as $checkouts
| (($checkouts | length) > 0 and ($checkouts | all((.with.ref // "") | trusted_ref))) as $reviewed
| "checked \($file):\($job)",
  (select($reviewed | not)
   | ($steps[] | select(.run != null) | .run | select(test("(^|[^:A-Za-z0-9_./-])(\\./)?ci/[A-Za-z0-9_.-]+\\.sh") or test("(GITHUB_WORKSPACE|github\\.workspace)[}\"]*/ci/"))
      | "\($file):\($job): runs a ci/ script from the pull request's checkout (use the base's copy: git show 'HEAD^1:ci/...')"),
     ($steps[] | select((.uses // "") | startswith("./"))
      | "\($file):\($job): uses \(.uses) from the pull request's checkout (check out the base or the default branch)"))
JQ

# check <workflow files...>: what the checker prints for them
check() {
  local f
  for f in "$@"; do
    yq -o=json '.' "$f" | jq -r --arg file "$(basename "$f")" "$program" || echo "ERROR: couldn't read $f"
  done
}

# --- 1. The real workflows ----------------------------------------------------------------------------------
out="$(check "$workflows"/*.yml)"
problems="$(grep -v '^checked ' <<<"$out")"
if [ -z "$problems" ]; then ok; else bad "the workflows' write jobs run code from the pull request:"$'\n'"$problems"; fi
# The jobs it must have looked at: a checker that reads nothing would pass everything.
for job in ci.yml:preview previews.yml:janitor _tf-plan.yml:comment _build-service.yml:push; do
  if grep -qxF "checked $job" <<<"$out"; then ok; else bad "the checker looked at $job, a job a pull request runs with write access"; fi
done
# And not at the ones it must skip: promote, report-on-main and the queue-time report run on main only; the plan
# takes an AWS role, not a write token.
for job in ci.yml:promote ci.yml:report-on-main queue-time.yml:report _tf-plan.yml:plan ci.yml:ci-ok; do
  if grep -qxF "checked $job" <<<"$out"; then bad "the checker skips $job"; else ok; fi
done

# --- 2. What it flags, and what it doesn't -------------------------------------------------------------------
# case_ <name> <flagged|clean> <workflow yaml>
case_() {
  local name=$1 want=$2 got
  printf '%s\n' "$3" >"$tmp/w.yml"
  got="$(check "$tmp/w.yml" | grep -v '^checked ')"
  if [ "$want" = flagged ] && [ -n "$got" ] && ! grep -q '^ERROR' <<<"$got"; then ok
  elif [ "$want" = clean ] && [ -z "$got" ]; then ok
  else bad "$name: want $want, got: ${got:-nothing}"; fi
}
co='actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1'
app='actions/create-github-app-token@f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc'

case_ "a write job running ci/ from the checkout" flagged "
on: pull_request
jobs:
  j:
    permissions: {contents: write}
    steps:
      - uses: $co
      - run: bash ci/x.sh"
case_ "the same, as ./ci/" flagged "
on: [pull_request]
jobs:
  j:
    permissions: {pull-requests: write}
    steps:
      - uses: $co
      - run: ./ci/x.sh arg"
case_ "the same, from the workspace's path" flagged "
on: pull_request
jobs:
  j:
    permissions: {contents: write}
    steps:
      - uses: $co
      - run: bash \"\$GITHUB_WORKSPACE/ci/x.sh\""
case_ "the base's copy (git show HEAD^1)" clean "
on: pull_request
jobs:
  j:
    permissions: {contents: write}
    steps:
      - uses: $co
        with: {fetch-depth: 2}
      - run: |
          git show 'HEAD^1:ci/x.sh' >\"\$RUNNER_TEMP/x.sh\"
          bash \"\$RUNNER_TEMP/x.sh\""
case_ "a local action in a write job" flagged "
on: {workflow_call: {}}
jobs:
  j:
    permissions: {contents: read, pull-requests: write}
    steps:
      - uses: $co
      - uses: ./.github/actions/x"
case_ "a local action after checking out the base" clean "
on: {workflow_call: {}}
jobs:
  j:
    permissions: {contents: read, pull-requests: write}
    steps:
      - uses: $co
        with: {ref: '\${{ github.event.pull_request.base.sha }}'}
      - uses: ./.github/actions/x"
case_ "ci/ from the default branch" clean "
on: {pull_request: {types: [closed]}}
jobs:
  j:
    permissions: {contents: write}
    steps:
      - uses: $co
        with: {ref: '\${{ github.event.repository.default_branch }}'}
      - run: bash ci/x.sh"
case_ "a reviewed checkout, then the pull request's" flagged "
on: pull_request
jobs:
  j:
    permissions: {contents: write}
    steps:
      - uses: $co
        with: {ref: '\${{ github.event.repository.default_branch }}'}
      - uses: $co
        with: {ref: '\${{ github.event.pull_request.head.sha }}'}
      - run: bash ci/x.sh"
case_ "write-all" flagged "
on: pull_request
jobs:
  j:
    permissions: write-all
    steps:
      - uses: $co
      - run: bash ci/x.sh"
case_ "a GitHub App token, with a read-only job token" flagged "
on: pull_request_target
jobs:
  j:
    permissions: {contents: read}
    steps:
      - uses: $app
      - uses: $co
      - run: bash ci/x.sh"
case_ "a job on main only" clean "
on: [push, pull_request]
jobs:
  j:
    if: github.ref == 'refs/heads/main' && (github.event_name == 'push' || github.event_name == 'workflow_dispatch')
    permissions: {contents: read}
    steps:
      - uses: $app
      - uses: $co
      - run: bash ci/x.sh"
case_ "not on main only: an || outside the parentheses" flagged "
on: pull_request
jobs:
  j:
    if: github.ref == 'refs/heads/main' || github.event_name == 'pull_request'
    permissions: {contents: write}
    steps:
      - uses: $co
      - run: bash ci/x.sh"
case_ "a read-only job" clean "
on: pull_request
jobs:
  j:
    permissions: {contents: read}
    steps:
      - uses: $co
      - run: bash ci/x.sh"
case_ "an AWS role only (id-token)" clean "
on: pull_request
jobs:
  j:
    permissions: {contents: read, id-token: write}
    steps:
      - uses: $co
      - run: bash ci/x.sh"
case_ "a workflow pull requests don't run" clean "
on: {schedule: [{cron: '0 * * * *'}]}
jobs:
  j:
    permissions: {contents: write}
    steps:
      - uses: $co
      - run: bash ci/x.sh"

echo "write-jobs tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

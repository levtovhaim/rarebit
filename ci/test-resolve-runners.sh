#!/usr/bin/env bash
# Tests for ci/resolve-runners.sh, run by make check (the ci-tests hook) and, on the runner
# image itself, by the runner policy workflow.
#   Part 1: the resolver's rules (precedence, fallbacks, refusals, outputs) on a fixture policy.
#   Part 2: the workflows: every runs-on reads the resolver's labels; runner-edge.yml holds no credentials.
#   Part 3: the real ci/runner-policy.yaml against what ADR 0005 decided. These are the
#           specification of the policy: change them only with the ADR.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
resolver="$here/resolve-runners.sh"
real="$here/runner-policy.yaml"
lint="$here/../.github/actionlint.yaml"
workflows="$here/../.github/workflows"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}

# check <name> <expected exit> <expected JSON, or empty to skip> [VAR=value ...]
check() {
  local name=$1 want_exit=$2 want=$3 out rc
  shift 3
  out="$(env -u RUNNER_FLEET -u RUNNER_LABEL -u GITHUB_STEP_SUMMARY -u GITHUB_OUTPUT -u GITHUB_ACTIONS "$@" bash "$resolver" 2>"$tmp/err")"
  rc=$?
  if [ "$rc" != "$want_exit" ]; then
    bad "$name: exit $rc, want $want_exit ($(tail -n1 "$tmp/err"))"
  elif [ -n "$want" ] && [ "$(jq -cS . <<<"$out")" != "$(jq -cS . <<<"$want")" ]; then
    bad "$name: got $out, want $want"
  else
    pass=$((pass + 1))
  fi
}

# assert <name> <command...>: passes when the command succeeds
assert() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then pass=$((pass + 1)); else bad "$name"; fi
}

# refute <name> <command...>: passes when the command fails
refute() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then bad "$name"; else pass=$((pass + 1)); fi
}

# --- Part 1: the rules ---------------------------------------------------------------------------
cat >"$tmp/policy.yaml" <<'EOF'
fleets:
  github: {linux: gh-linux, windows: gh-windows, macos: gh-macos}
  vendor: {linux: vendor-linux, windows: vendor-windows}
runner_groups: {github: GH, vendor: VG}
github_only: [secret]
classes:
  big: {linux: vendor, windows: github, macos: github}
  small: {linux: github}
  secret: {linux: github}
EOF
P="RUNNER_POLICY=$tmp/policy.yaml"
by_policy='{"big":{"linux":"vendor-linux","windows":"gh-windows","macos":"gh-macos"},"small":{"linux":"gh-linux"},"secret":{"linux":"gh-linux"}}'
all_github='{"big":{"linux":"gh-linux","windows":"gh-windows","macos":"gh-macos"},"small":{"linux":"gh-linux"},"secret":{"linux":"gh-linux"}}'

check "unset RUNNER_FLEET uses the policy" 0 "$by_policy" "$P"
check "empty RUNNER_FLEET uses the policy" 0 "$by_policy" "$P" RUNNER_FLEET=
check "RUNNER_FLEET=policy uses the policy" 0 "$by_policy" "$P" RUNNER_FLEET=policy
check "RUNNER_FLEET=github moves every class and OS to github" 0 "$all_github" "$P" RUNNER_FLEET=github
check "RUNNER_FLEET=vendor moves what it can; macOS and github_only stay on github" 0 \
  '{"big":{"linux":"vendor-linux","windows":"vendor-windows","macos":"gh-macos"},"small":{"linux":"vendor-linux"},"secret":{"linux":"gh-linux"}}' "$P" RUNNER_FLEET=vendor
check "RUNNER_LABEL replaces the Linux labels, except github_only" 0 \
  '{"big":{"linux":"vendor-linux","windows":"gh-windows","macos":"gh-macos"},"small":{"linux":"vendor-linux"},"secret":{"linux":"gh-linux"}}' "$P" RUNNER_LABEL=vendor-linux
check "RUNNER_LABEL can be a github Linux label" 0 \
  '{"big":{"linux":"gh-linux","windows":"gh-windows","macos":"gh-macos"},"small":{"linux":"gh-linux"},"secret":{"linux":"gh-linux"}}' "$P" RUNNER_LABEL=gh-linux
check "the kill switch wins over a vendor RUNNER_LABEL" 0 "$all_github" "$P" RUNNER_FLEET=github RUNNER_LABEL=vendor-linux
check "a github RUNNER_LABEL still applies with RUNNER_FLEET=github" 0 "$all_github" "$P" RUNNER_FLEET=github RUNNER_LABEL=gh-linux
check "RUNNER_LABEL wins over RUNNER_FLEET=vendor on Linux" 0 \
  '{"big":{"linux":"gh-linux","windows":"vendor-windows","macos":"gh-macos"},"small":{"linux":"gh-linux"},"secret":{"linux":"gh-linux"}}' "$P" RUNNER_FLEET=vendor RUNNER_LABEL=gh-linux
check "refuses a RUNNER_FLEET that isn't a fleet's name" 2 "" "$P" RUNNER_FLEET=GitHub
check "refuses a RUNNER_FLEET with a space" 2 "" "$P" "RUNNER_FLEET=vendor github"
check "refuses a RUNNER_FLEET with a line break" 2 "" "$P" RUNNER_FLEET=$'github\n::warning::from the variable'
assert "and never prints it raw, where a line of it could be a workflow command" \
  bash -c "! grep -q '^::warning::from the variable' '$tmp/err'"
# The runner also reads the older ##[command] form, anywhere in a line.
for var in RUNNER_FLEET RUNNER_LABEL; do
  check "refuses a $var with a ##[command] in it" 2 "" "$P" "$var="$'x\n##[set-output name=labels]{"secret":{"linux":"evil"}}'
  assert "and names $var in the message" grep -q "^resolve-runners: $var " "$tmp/err"
  refute "and never prints $var's ##[ whole" grep -qF '##[' "$tmp/err"
done
check "refuses a RUNNER_FLEET the policy has no fleet for" 2 "" "$P" RUNNER_FLEET=someone-else
assert "and says which values it takes" grep -q 'the policy has no fleet someone-else: use policy, or one of github, vendor' "$tmp/err"
check "refuses a RUNNER_LABEL with a space" 2 "" "$P" "RUNNER_LABEL=ubuntu latest"
# shellcheck disable=SC2016 # a literal ${{ }} on purpose: a variable that holds an expression must be refused
check "refuses a RUNNER_LABEL with an expression" 2 "" "$P" 'RUNNER_LABEL=${{ github.actor }}'
check "refuses a RUNNER_LABEL that isn't in fleets (self-hosted matches any runner)" 2 "" "$P" RUNNER_LABEL=self-hosted
assert "and says which labels it takes" grep -q 'RUNNER_LABEL self-hosted is not a Linux label in fleets: use one of gh-linux, vendor-linux' "$tmp/err"
check "refuses a RUNNER_LABEL that isn't a Linux label" 2 "" "$P" RUNNER_LABEL=gh-windows
check "refuses a missing policy file" 2 "" "RUNNER_POLICY=$tmp/none.yaml"

refuse() { # refuse <name> <the reason it gives> <policy YAML> [VAR=value ...]
  local name=$1 reason=$2 yaml=$3
  shift 3
  printf '%s\n' "$yaml" >"$tmp/broken.yaml"
  check "$name" 2 "" "RUNNER_POLICY=$tmp/broken.yaml" "$@"
  assert "$name: and says why" grep -qF -- "$reason" "$tmp/err"
}
# What every policy below has, so that each is refused for the one thing that's wrong with it.
G='runner_groups: {github: GH, vendor: VG}
github_only: [keep]'
K='keep: {linux: github}'
refuse "refuses a class that names an unknown fleet" "names fleet someone-else, which isn't in fleets" \
  "fleets: {github: {linux: gh}}
$G
classes: {$K, a: {linux: someone-else}}"
refuse "refuses a fleet without a runner for the OS" "fleet vendor has no macos runner" \
  "fleets: {github: {linux: gh, macos: m}, vendor: {linux: vl}}
$G
classes: {$K, a: {macos: vendor}}"
refuse "refuses an OS name it doesn't know" "names OS linux-arm" \
  "fleets: {github: {linux: gh}}
$G
classes: {$K, a: {linux-arm: github}}"
refuse "refuses a policy without classes" "the policy has no classes" \
  "fleets: {github: {linux: gh}}
$G
classes: {}"
refuse "refuses a class without an OS" "class a names no OS" \
  "fleets: {github: {linux: gh}}
$G
classes: {$K, a: {}}"
refuse "refuses a policy without a github fleet" "the policy has no fleets.github" \
  "fleets: {vendor: {linux: vl}}
$G
classes: {$K, a: {linux: vendor}}"
refuse "refuses a fleet label that isn't a runner label" "a label in fleets is not a runner label" \
  "fleets: {github: {linux: 'ubuntu 24.04'}}
$G
classes: {$K, a: {linux: github}}"
refuse "refuses a fleet without a runner group" "runner_groups names no group for some fleet" \
  "fleets: {github: {linux: gh}, vendor: {linux: vl}}
runner_groups: {github: GH}
github_only: [keep]
classes: {$K, a: {linux: github}}"
refuse "refuses a github_only class that the policy sends elsewhere" "class a is github_only, but the policy sends it to vendor" \
  "fleets: {github: {linux: gh}, vendor: {linux: vl}}
runner_groups: {github: GH, vendor: VG}
github_only: [a]
classes: {a: {linux: vendor}}"
refuse "refuses a github_only entry that isn't a class" "github_only names a class that does not exist: nobody" \
  "fleets: {github: {linux: gh}}
runner_groups: {github: GH, vendor: VG}
github_only: [nobody]
classes: {a: {linux: github}}"
# Without the list, RUNNER_FLEET=vendor would move the classes that hold credentials or decide merges.
for only in "" "github-only: [a]" "github_only: []" "github_only:" "github_only: a"; do
  refuse "refuses a policy with no github_only list ('$only')" "github_only must be a list of class names, with at least one" \
    "fleets: {github: {linux: gh}, vendor: {linux: vl}}
runner_groups: {github: GH, vendor: VG}
$only
classes: {a: {linux: github}}" RUNNER_FLEET=vendor
done
refuse "refuses a policy file with two YAML documents" "the policy file has 2 YAML documents" \
  "fleets: {github: {linux: gh}}
$G
classes: {$K, a: {linux: github}}
---
classes: {b: {linux: github}}"
refuse "refuses a fleet named policy: RUNNER_FLEET=policy means the file" "a fleet can't be named policy" \
  "fleets: {github: {linux: gh}, policy: {linux: vl}}
runner_groups: {github: GH, policy: VG}
github_only: [keep]
classes: {$K, a: {linux: github}}"
refuse "refuses a vendor RUNNER_LABEL when the policy has no such fleet, with the kill switch on too" \
  "RUNNER_LABEL vendor-linux is not a Linux label in fleets" \
  "fleets: {github: {linux: gh}}
$G
classes: {$K, a: {linux: github}}" RUNNER_FLEET=github RUNNER_LABEL=vendor-linux
refuse "refuses RUNNER_FLEET=vendor when the policy has no such fleet" "the policy has no fleet vendor" \
  "fleets: {github: {linux: gh}}
$G
classes: {$K, a: {linux: github}}" RUNNER_FLEET=vendor

# The step outputs: four lines, each name=<one line of JSON>.
env -u RUNNER_FLEET -u RUNNER_LABEL -u GITHUB_ACTIONS GITHUB_OUTPUT="$tmp/out" GITHUB_STEP_SUMMARY="$tmp/summary" \
  RUNNER_POLICY="$tmp/policy.yaml" bash "$resolver" >/dev/null 2>&1
assert "GITHUB_OUTPUT gets labels, fleets, groups and pairs, one line each" \
  test "$(cut -d= -f1 "$tmp/out" | paste -sd, -)" = labels,fleets,groups,pairs
assert "the fleets output names the fleet each job lands on" \
  test "$(sed -n 's/^fleets=//p' "$tmp/out" | jq -r '.big.linux + "," + .big.windows + "," + .secret.linux')" = vendor,github,github
assert "the groups output names the runner group each job must report" \
  test "$(sed -n 's/^groups=//p' "$tmp/out" | jq -r '.big.linux + "," + .small.linux')" = VG,GH
assert "the pairs output lists every class and OS" \
  test "$(sed -n 's/^pairs=//p' "$tmp/out" | jq -c 'map(.class + "/" + .os) | sort')" = '["big/linux","big/macos","big/windows","secret/linux","small/linux"]'
# shellcheck disable=SC2016 # the backticks are the table's Markdown, matched literally
assert "the job summary has the table" grep -q '| big | linux | vendor | vendor | `vendor-linux` | policy |' "$tmp/summary"

# --- Part 2: the workflows -----------------------------------------------------------------------
# Every runs-on reads the resolver's labels (needs.runners.outputs.labels, or inputs.runner-labels in a
# reusable workflow), on one line. The exceptions name labels on purpose (ADR 0005): the resolver's own
# job, the spike, and runner-edge.yml's measured jobs, whose labels are the policy's `fleets` (ADR 0065).
resolved='runs-on:[[:space:]]*\$\{\{[[:space:]]*fromJSON\((needs\.runners\.outputs\.labels|inputs\.runner-labels)\)'
# grep over every workflow file, .yml and .yaml: GitHub runs both.
in_workflows() { grep -rnE --include='*.yml' --include='*.yaml' -- "$1" "$workflows"; }
other="$(in_workflows '^[[:space:]]*runs-on:' | grep -vE "$resolved" |
  grep -vE '/(_runners|spike-runner)\.yml:' |
  grep -vE '/runner-edge\.yml:[0-9]+:[[:space:]]*runs-on:[[:space:]]*\$\{\{[[:space:]]*matrix\.target\.label[[:space:]]*\}\}[[:space:]]*$' || true)"
assert "every runs-on outside _runners.yml, spike-runner.yml and runner-edge.yml's measured jobs reads the resolver's labels" \
  test -z "$other"
[ -z "$other" ] || echo "  runs-on not from the resolver: $other" >&2

# No workflow names a label of the vendor fleet that ended with its trial (ADR 0184): nothing serves those
# labels, so a job on one would wait a day with no error.
gone="$(in_workflows '^[^#]*incredibuild-' || true)"
assert "no workflow asks for an incredibuild-* label" test -z "$gone"
[ -z "$gone" ] || echo "  a label nothing serves: $gone" >&2

# runner-edge.yml measures every fleet of the policy, a vendor's too when there is one, so it holds nothing
# worth taking there.
edge="$workflows/runner-edge.yml"
refute "runner-edge.yml uses no secrets" grep -q 'secrets\.' "$edge"
refute "runner-edge.yml asks for no OIDC token" grep -q 'id-token' "$edge"
refute "runner-edge.yml grants no write permission" grep -qE ':[[:space:]]*write' "$edge"
refute "runner-edge.yml never runs on a pull request" grep -qE '^[[:space:]]*pull_request' "$edge"

# --- Part 3: the real policy (ADRs 0005, 0184) ---------------------------------------------------
q() { yq -o=json "$1" "$real"; }

check "the real policy resolves (policy)" 0 "" RUNNER_FLEET=policy
check "the real policy resolves (github)" 0 "" RUNNER_FLEET=github
check "the real policy resolves (RUNNER_LABEL=ubuntu-24.04)" 0 "" RUNNER_LABEL=ubuntu-24.04
check "the real policy refuses RUNNER_FLEET=incredibuild: nothing serves its labels since the trial ended" 2 "" RUNNER_FLEET=incredibuild
assert "and says which values it takes" grep -q 'the policy has no fleet incredibuild: use policy, or one of github' "$tmp/err"
check "the real policy refuses a vendor RUNNER_LABEL" 2 "" RUNNER_LABEL=incredibuild-ubuntu-2404
check "with the kill switch on too" 2 "" RUNNER_FLEET=github RUNNER_LABEL=incredibuild-ubuntu-2404

assert "the classes are heavy-build, docker, e2e, tf-plan, gate and light" \
  test "$(q '.classes | keys | sort' | jq -c .)" = '["docker","e2e","gate","heavy-build","light","tf-plan"]'
assert "every class runs on Linux" \
  test "$(q '[.classes[] | has("linux")] | all')" = true
assert "tf-plan runs on Linux only: Terraform plans are Linux jobs" \
  test "$(q '.classes["tf-plan"] | keys' | jq -c .)" = '["linux"]'
assert "docker runs on Linux only: the images are Linux images" \
  test "$(q '.classes.docker | keys' | jq -c .)" = '["linux"]'
assert "GitHub-hosted runners are the only fleet (ADR 0184)" \
  test "$(q '.fleets | keys' | jq -c .)" = '["github"]'
assert "every class goes to GitHub-hosted runners on every OS (ADR 0184)" \
  test "$(q '.classes' | jq -c '[.[][]] | unique')" = '["github"]'
assert "heavy-build, e2e and light run on all three OSes" \
  test "$(q '.classes' | jq -c '[."heavy-build", .e2e, .light] | map(keys) | unique')" = '[["linux","macos","windows"]]'
assert "heavy-build and e2e aren't github_only: they hold no credential, so a fleet added later may run them (ADR 0119)" \
  test "$(q '[(.github_only // [])[] | select(. == "e2e" or . == "heavy-build")] | length')" = 0
assert "docker and tf-plan are github_only: they take AWS roles, and a token minted on a vendor's machine works as well as one minted on GitHub's (ADR 0038)" \
  test "$(q '[(.github_only // [])[] | select(. == "docker" or . == "tf-plan")] | length')" = 2
assert "gate is github_only and Linux only: a vendor's runner never picks the checks or decides ci-ok (ADR 0043)" \
  test "$(q '.' | jq '((.github_only // []) | index("gate")) != null and (.classes.gate | keys) == ["linux"]')" = true
assert "the github fleet's labels are GitHub-hosted labels" \
  test "$(q '[.fleets.github[] | test("^(ubuntu|windows|macos)-[0-9]")] | all')" = true
assert "every fleet has a runner group" \
  test "$(q '[.fleets | keys[]] - (.runner_groups | keys) | length')" = 0
for mode in policy github; do
  assert "RUNNER_FLEET=$mode resolves to GitHub-hosted labels only" \
    bash -c "test \"\$(RUNNER_FLEET=$mode bash '$resolver' 2>/dev/null | jq '[.[][] | test(\"^(ubuntu|windows|macos)-[0-9]\")] | length > 0 and all')\" = true"
done
# actionlint's list of labels it can't know is exactly the labels of the fleets that aren't GitHub's: one too
# few fails a workflow that names it, one too many hides a label nothing serves.
assert "actionlint knows the other fleets' labels, and no more" \
  test "$(yq -o=json '.["self-hosted-runner"].labels' "$lint" | jq -c 'sort')" = "$(q '[.fleets | to_entries[] | select(.key != "github") | .value[]]' | jq -c 'sort')"

# --- Part 4: the verify job's verdict on the probes (ci/probe-verdict.sh) -------------------------
verdict="$here/probe-verdict.sh"
now="$(jq -n '"2026-11-30T14:45:00Z" | fromdateiso8601')"
groups='{"heavy-build":{"linux":"vendor","macos":"GitHub Actions"},"e2e":{"macos":"GitHub Actions"},"light":{"macos":"GitHub Actions"}}'

# probe <name> <status> <conclusion> <label> <runner> <group> <minutes since created>: one job as the
# jobs API returns it; an empty conclusion, runner or group is null, as for a job with no runner.
probe() {
  jq -nc --arg n "$1" --arg s "$2" --arg c "$3" --arg l "$4" --arg r "$5" --arg g "$6" --argjson ago "$7" \
    --argjson now "$now" 'def orNull: if . == "" then null else . end;
      {name: $n, status: $s, conclusion: ($c | orNull), labels: [$l], runner_name: ($r | orNull),
       runner_group_name: ($g | orNull), created_at: ($now - $ago * 60 | todateiso8601)}'
}
vendor_ok="$(probe "heavy-build on linux" completed success vendor-linux vendor-run-1 vendor 2)"
vendor_queued_5="$(probe "heavy-build on linux" queued "" vendor-linux "" "" 5)"
vendor_queued_11="$(probe "heavy-build on linux" queued "" vendor-linux "" "" 11)"
vendor_wrong_group="$(probe "heavy-build on linux" completed success vendor-linux "GitHub Actions 9" "GitHub Actions" 2)"
light_ok="$(probe "light on macos" completed success macos-26 "GitHub Actions 1" "GitHub Actions" 15)"
light_running="$(probe "light on macos" in_progress "" macos-26 "GitHub Actions 1" "GitHub Actions" 11)"
light_failed="$(probe "light on macos" completed failure macos-26 "GitHub Actions 1" "GitHub Actions" 15)"
heavy_mac_ok="$(probe "heavy-build on macos" completed success macos-26 "GitHub Actions 2" "GitHub Actions" 15)"
heavy_mac_queued_11="$(probe "heavy-build on macos" queued "" macos-26 "" "" 11)"
heavy_mac_dropped="$(probe "heavy-build on macos" completed cancelled macos-26 "" "" 15)"
e2e_mac_ok="$(probe "e2e on macos" completed success macos-26 "GitHub Actions 3" "GitHub Actions" 15)"
e2e_mac_queued_11="$(probe "e2e on macos" queued "" macos-26 "" "" 11)"
e2e_mac_dropped="$(probe "e2e on macos" completed cancelled macos-26 "" "" 15)"

# verdict <name> <expected exit> <text the output must contain, or empty> <probe JSON...>; WANT is the
# number of probes given unless set, and GROUPS_JSON replaces the expected groups.
verdict() {
  local name=$1 want_exit=$2 want_text=$3 rc
  shift 3
  printf '%s\n' "$@" | jq -sc . | EXPECTED_GROUPS="${GROUPS_JSON:-$groups}" WANT="${WANT:-$#}" NOW="$now" \
    GITHUB_STEP_SUMMARY="$tmp/summary-$pass-$fail" bash "$verdict" >"$tmp/verdict" 2>&1
  rc=$?
  if [ "$rc" != "$want_exit" ]; then
    bad "$name: exit $rc, want $want_exit ($(tail -n1 "$tmp/verdict"))"
  elif [ -n "$want_text" ] && ! grep -qF -- "$want_text" "$tmp/verdict"; then
    bad "$name: no '$want_text' in: $(cat "$tmp/verdict")"
  else
    pass=$((pass + 1))
  fi
}

# raw_verdict <name> <expected exit> <stdin> [VAR=value ...]: the input as given, not built from probes.
raw_verdict() {
  local name=$1 want_exit=$2 input=$3 rc
  shift 3
  env EXPECTED_GROUPS="$groups" WANT=1 NOW="$now" "$@" bash "$verdict" <<<"$input" >"$tmp/verdict" 2>&1
  rc=$?
  if [ "$rc" = "$want_exit" ]; then pass=$((pass + 1)); else bad "$name: exit $rc, want $want_exit ($(tail -n1 "$tmp/verdict"))"; fi
}

verdict "every probe passed in its group: pass" 0 "" "$vendor_ok" "$light_ok" "$heavy_mac_ok" "$e2e_mac_ok"
WANT=4 verdict "a probe the API doesn't list yet: wait" 75 "" "$vendor_ok" "$light_ok" "$heavy_mac_ok"
verdict "a probe queued for 5 minutes: wait" 75 "" "$vendor_queued_5" "$light_ok" "$heavy_mac_ok"
verdict "the vendor's probe queued for 11 minutes, alone on its label: its fleet isn't taking jobs" 1 \
  "isn't taking jobs: heavy-build on linux" "$vendor_queued_11" "$light_ok" "$heavy_mac_ok"
verdict "two macOS probes queued for 11 minutes while the third passed: wait, since a late runner must still be checked" 75 "" \
  "$vendor_ok" "$light_ok" "$heavy_mac_queued_11" "$e2e_mac_queued_11"
verdict "the same two dropped by GitHub, as on 2026-11-30: pass" 0 \
  "::warning::heavy-build on macos: GitHub dropped it without a runner on macos-26; light on macos passed" \
  "$vendor_ok" "$light_ok" "$heavy_mac_dropped" "$e2e_mac_dropped"
assert "and each gets a warning" test "$(grep -c '::warning::' "$tmp/verdict")" = 2
verdict "a dropped probe with no other probe passing on its label: fail" 1 "heavy-build on macos: cancelled" \
  "$vendor_ok" "$heavy_mac_dropped"
verdict "a probe that 'succeeded' without a runner: fail" 1 "heavy-build on macos: success in runner group ''" \
  "$vendor_ok" "$light_ok" "$(probe "heavy-build on macos" completed success macos-26 "" "" 15)"
verdict "queued for 11 minutes while another probe on its label is still running: wait" 75 "" \
  "$vendor_ok" "$light_running" "$heavy_mac_queued_11"
verdict "a probe in the wrong runner group: fail" 1 "expected 'vendor'" "$vendor_wrong_group" "$light_ok"
verdict "a failed probe: fail" 1 "light on macos: failure" "$vendor_ok" "$light_failed"
GROUPS_JSON='{"heavy-build":{"linux":"vendor"},"e2e":{"macos":"other"},"light":{"macos":"GitHub Actions"}}' \
  verdict "a probe on the same label passed, but in another expected group: no proof" 1 "isn't taking jobs: e2e on macos" \
  "$vendor_ok" "$light_ok" "$e2e_mac_queued_11"
verdict "a probe the policy has no group for: fail" 1 "expected 'no group: not in the policy'" \
  "$vendor_ok" "$(probe "docker on linux" completed success ubuntu-24.04 "GitHub Actions 5" "" 2)"
verdict "a runner whose name carries a field separator can't rewrite the verdict" 1 "in runner group 'Default'" \
  "$vendor_ok" "$(probe "light on macos" completed success macos-26 $'rogue\x1fcovered' Default 15)"
verdict "nor one whose name carries a newline" 1 "in runner group 'Default'" \
  "$vendor_ok" "$(probe "light on macos" completed success macos-26 $'rogue\ncovered\x1fx' Default 15)"
raw_verdict "empty input: fail, not pass" 1 ""
raw_verdict "input that isn't an array: fail" 1 '{"jobs": []}'
raw_verdict "WANT of 0: refused" 1 "[$vendor_ok]" WANT=0
verdict "the job summary gets the table" 0 "" "$vendor_ok" "$light_ok" "$heavy_mac_dropped"
assert "with the probe GitHub dropped" grep -q '| heavy-build on macos | dropped by GitHub | | GitHub Actions | light on macos passed on macos-26 |' "$tmp"/summary-*
assert "the runner policy workflow runs on a change to the verdict" grep -qx '      - ci/probe-verdict.sh' "$workflows/runner-policy.yml"
# shellcheck disable=SC2016 # the ${{ }} is the workflow's expression, matched literally
assert "the verify job runs on the gate class, which never leaves GitHub's runners" \
  grep -qF 'runs-on: ${{ fromJSON(needs.runners.outputs.labels).gate.linux }}' <(sed -n '/^  verify:/,/^  [a-z]/p' "$workflows/runner-policy.yml")
assert "and gate is github_only" test "$(yq -o=json '.github_only | any_c(. == "gate")' "$real")" = true

echo "runner policy tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

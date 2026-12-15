#!/usr/bin/env bash
# Tests for the plan job's moved-unit check (ci/tf-plan-moved-units.sh, ADR 0173), run by make check (the
# ci-tests hook): pull requests that add and remove units, against plans and states of the test's own, with a
# stub in place of terragrunt that prints a removed unit's state.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/tf-plan-moved-units.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}
ok() { pass=$((pass + 1)); }

command -v jq >/dev/null || { echo "test-tf-plan-moved-units.sh: needs jq (mise install)" >&2; exit 2; }

# The stub: prints states/<unit with / as _>.json for the unit it runs in, or fails when that is a .fail file.
cat >"$tmp/terragrunt" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "show -json" ] || { echo "stub: unexpected arguments: $*" >&2; exit 3; }
unit="${PWD#"$STUB_BASE"/}"
echo "$unit" >>"$STUB_CALLS"
f="$STUB_STATES/${unit//\//_}"
[ -e "$f.fail" ] && { echo "stub: AccessDenied reading the state" >&2; exit 1; }
cat "$f.json"
EOF
chmod +x "$tmp/terragrunt"

# Plans (terragrunt show -json tfplan) and states (terragrunt show -json).
res() { # <count> <mode> <prefix>: that many resources
  local i out=""
  for ((i = 0; i < $1; i++)); do out+="${out:+,}{\"address\":\"$3.r$i\",\"mode\":\"$2\",\"type\":\"aws_x\",\"name\":\"r$i\"}"; done
  echo "[$out]"
}
changes() { # <count> <actions as JSON>
  local i out=""
  for ((i = 0; i < $1; i++)); do out+="${out:+,}{\"address\":\"aws_x.r$i\",\"mode\":\"managed\",\"change\":{\"actions\":$2}}"; done
  echo "[$out]"
}
plan_create() { echo "{\"format_version\":\"1.2\",\"resource_changes\":$(changes "$1" '["create"]')}"; }
plan_create_after_data() { # a data source read into the prior state, every managed resource to create
  echo "{\"format_version\":\"1.2\",\"prior_state\":{\"values\":{\"root_module\":{\"resources\":$(res 1 data data.aws_y)}}},\"resource_changes\":$(changes "$1" '["create"]')}"
}
plan_nochange() { echo "{\"format_version\":\"1.2\",\"prior_state\":{\"values\":{\"root_module\":{\"resources\":$(res "$1" managed aws_x)}}},\"resource_changes\":$(changes "$1" '["no-op"]')}"; }
plan_add_one() { # a state with resources (nothing to do for them) and one new resource to create
  echo "{\"format_version\":\"1.2\",\"prior_state\":{\"values\":{\"root_module\":{\"resources\":$(res "$1" managed aws_x)}}},\"resource_changes\":$(changes "$1" '["no-op"]' | sed 's/]$//'),{\"address\":\"aws_x.new\",\"mode\":\"managed\",\"change\":{\"actions\":[\"create\"]}}]}"
}
plan_import() { # import blocks adopt the old resources: on an empty state, nothing to create
  local i out=""
  for ((i = 0; i < $1; i++)); do out+="${out:+,}{\"address\":\"aws_x.r$i\",\"mode\":\"managed\",\"change\":{\"actions\":[\"no-op\"],\"importing\":{\"id\":\"r$i\"}}}"; done
  echo "{\"format_version\":\"1.2\",\"resource_changes\":[$out]}"
}
plan_update() { echo "{\"format_version\":\"1.2\",\"prior_state\":{\"values\":{\"root_module\":{\"resources\":$(res "$1" managed aws_x)}}},\"resource_changes\":$(changes 1 '["update"]')}"; }
plan_none() { echo '{"format_version":"1.2"}'; }
state() { echo "{\"format_version\":\"1.0\",\"values\":{\"root_module\":{\"resources\":$(res "$1" managed aws_x)}}}"; }
state_child() { echo "{\"format_version\":\"1.0\",\"values\":{\"root_module\":{\"child_modules\":[{\"address\":\"module.m\",\"resources\":$(res "$1" managed module.m.aws_x)}]}}}"; }
state_empty() { echo '{"format_version":"1.0"}'; }

# A fresh case: base and head units (space-separated), then the plans and states it writes.
setup() {
  rm -rf "$tmp/c"
  mkdir -p "$tmp/c/base" "$tmp/c/head" "$tmp/c/plans" "$tmp/c/states"
  : >"$tmp/c/calls"
  local u
  for u in $1; do mkdir -p "$tmp/c/base/$u" && echo 'include "root" {}' >"$tmp/c/base/$u/terragrunt.hcl"; done
  for u in $2; do mkdir -p "$tmp/c/head/$u" && echo 'include "root" {}' >"$tmp/c/head/$u/terragrunt.hcl"; done
}
plan() { "$2" "${@:3}" >"$tmp/c/plans/${1//\//_}.json"; }
st() { "$2" "${@:3}" >"$tmp/c/states/${1//\//_}.json"; }

# verdict <name> <want exit> [VAR=value ...]
verdict() {
  local name=$1 want=$2 rc=0
  shift 2
  env STUB_BASE="$tmp/c/base" STUB_STATES="$tmp/c/states" STUB_CALLS="$tmp/c/calls" TERRAGRUNT="$tmp/terragrunt" "$@" \
    bash "$script" "$tmp/c/plans" "$tmp/c/base" "$tmp/c/head" >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" = "$want" ]; then ok; else bad "$name: exit $rc, want $want: $(tr '\n' ' ' <"$tmp/out")"; fi
}
has() { # <name> <file> <fixed string>
  if grep -qF -- "$3" "$2"; then ok; else bad "$1: no '$3' in $(basename "$2"): $(tr '\n' ' ' <"$2")"; fi
}
calls() { # <name> <want the stub's calls, space-separated>
  local got
  got="$(tr '\n' ' ' <"$tmp/c/calls" | sed 's/ $//')"
  if [ "$got" = "$2" ]; then ok; else bad "$1: terragrunt ran in '$got', want '$2'"; fi
}

# A unit renamed before its state was moved: the new key is empty, the old one still holds 3 resources.
setup "_global/ecr prod/old" "_global/ecr prod/new"
plan prod/new plan_create 3
plan _global/ecr plan_nochange 8
st prod/old state 3
verdict "moved, the state not yet" 1
has "moved: the comment names the new unit" "$tmp/c/plans/moved.md" 'prod/new (3 to add)'
has "moved: the comment names the old unit" "$tmp/c/plans/moved.md" 'prod/old (3 resources)'
has "moved: the comment points at the runbook" "$tmp/c/plans/moved.md" 'Move or rename a unit'
has "moved: an error for the log" "$tmp/out" '::error::removed unit prod/old (3 resources) still holds resources'
calls "moved: only the removed unit's state is read" "prod/old"

# The runbook's move: the state pushed to the new key first, so the new unit plans no changes.
setup "prod/old" "prod/new"
plan prod/new plan_nochange 3
st prod/old state 3
verdict "moved with its state" 0
calls "moved with its state: no state read" ""
if [ -e "$tmp/c/plans/moved.md" ]; then bad "moved with its state: a comment was written"; else ok; fi

# A move by import blocks: the new unit adopts the old resources, it creates nothing.
setup "prod/old" "prod/new"
plan prod/new plan_import 3
st prod/old state 3
verdict "moved by import blocks" 0
calls "import blocks: no state read" ""

# A new unit in a pull request that removes none.
setup "_global/ecr" "_global/ecr _global/new"
plan _global/new plan_create 4
verdict "a new unit" 0
calls "a new unit: no state read" ""

# A removed unit, nothing added.
setup "_global/ecr prod/old" "_global/ecr"
st prod/old state 3
verdict "a removed unit alone" 0

# A unit moved while its resources are all destroyed (prod while it's down): its old state is empty.
setup "prod/eks" "prod/cluster"
plan prod/cluster plan_create 69
st prod/eks state_empty
verdict "moved while destroyed" 0
calls "moved while destroyed: the old state read" "prod/eks"

# The runbook's move, and the same pull request adds a resource: one create, but on a state that has the others.
setup "prod/old" "prod/new"
plan prod/new plan_add_one 3
st prod/old state 3
verdict "moved with its state, one resource added" 0
setup "prod/old" "prod/new"
plan prod/new plan_update 3
st prod/old state 3
verdict "moved with its state, one resource changed" 0

# Data sources read into the prior state don't make it a state with resources.
setup "prod/old" "prod/new"
plan prod/new plan_create_after_data 2
st prod/old state 2
verdict "data sources only in the prior state" 1

# The old state's resources sit in a module.
setup "prod/old" "prod/new"
plan prod/new plan_create 2
st prod/old state_child 2
verdict "the old resources in a module" 1
has "module resources counted" "$tmp/out" 'prod/old (2 resources)'

# An added unit whose plan failed has no JSON: its failure fails the job already.
setup "prod/old" "prod/new"
st prod/old state 3
verdict "the added unit's plan failed" 0
calls "plan failed: no state read" ""

# An added unit with nothing in it.
setup "prod/old" "prod/new"
plan prod/new plan_none
st prod/old state 3
verdict "an added unit with no resources" 0

# Private units: the role can't read their state (ADR 0042); a removed unit is private by the base's list.
setup "_global/cost-alerts" "_global/budgets"
plan _global/budgets plan_create 5
verdict "a private unit removed" 0 BASE_PRIVATE_UNITS=$'_global/cost-alerts\n_global/other'
has "private removed: a warning" "$tmp/out" '::warning::_global/cost-alerts: removed, with private state'
has "private removed: the comment asks to check by hand" "$tmp/c/plans/moved.md" "- removed, private state: \`_global/cost-alerts\`"
calls "private removed: its state not read" ""
# A private unit renamed in the private list too: neither side can be seen, so a check by hand.
setup "_global/alerting" "_global/alerts"
verdict "a private unit renamed" 0 BASE_PRIVATE_UNITS="_global/alerting" PRIVATE_UNITS="_global/alerts"
has "private renamed: the new name" "$tmp/c/plans/moved.md" "- added, private state: \`_global/alerts\`"
has "private renamed: the old name" "$tmp/c/plans/moved.md" "- removed, private state: \`_global/alerting\`"
# A unit moved to a private name: the old state is readable, the new unit isn't planned.
setup "prod/old" "_global/cost-alerts"
st prod/old state 3
verdict "a private unit added" 0 PRIVATE_UNITS="_global/cost-alerts"
has "private added: the comment asks to check by hand" "$tmp/c/plans/moved.md" "- added, private state: \`_global/cost-alerts\`"
# Only the base's list makes a removed unit private: the head's can't hide one.
setup "prod/old" "prod/new"
plan prod/new plan_create 3
st prod/old state 3
verdict "a removed unit private only in the head's list" 1 PRIVATE_UNITS="prod/old"
calls "head-only private: its state read" "prod/old"
# Private units elsewhere, none added or removed: no note.
setup "prod/old" "prod/new"
plan prod/new plan_nochange 3
verdict "no private unit involved" 0 PRIVATE_UNITS="_global/cost-alerts" BASE_PRIVATE_UNITS="_global/cost-alerts"
if [ -e "$tmp/c/plans/moved.md" ]; then bad "no private unit involved: a comment was written"; else ok; fi

# A removed unit's state can't be read: fail closed.
setup "prod/old" "prod/new"
plan prod/new plan_create 3
touch "$tmp/c/states/prod_old.fail"
verdict "the old state unreadable" 2
has "unreadable: says so" "$tmp/out" "::error::prod/old: removed by this pull request, and its state couldn't be read"
has "unreadable: the comment says so" "$tmp/c/plans/moved.md" "couldn't tell"
setup "prod/old" "prod/new"
plan prod/new plan_create 3
echo 'No state.' >"$tmp/c/states/prod_old.json"
verdict "the old state not JSON" 2
# terragrunt exits 0 and prints nothing (an exclude block), or two documents: not "no resources".
setup "prod/old" "prod/new"
plan prod/new plan_create 3
: >"$tmp/c/states/prod_old.json"
verdict "the old state empty output" 2
setup "prod/old" "prod/new"
plan prod/new plan_create 3
{ state_empty; state 3; } >"$tmp/c/states/prod_old.json"
verdict "the old state two documents" 2
setup "prod/old" "prod/new"
plan prod/new plan_create 3
echo '{"values":{"root_module":{}}}' >"$tmp/c/states/prod_old.json"
verdict "the old state not from terraform show" 2
# A plan that isn't one terraform show -json document.
setup "prod/old" "prod/new"
{ plan_create 3; plan_create 3; } >"$tmp/c/plans/prod_new.json"
st prod/old state 3
verdict "the added plan two documents" 2
has "two-document plan: the comment says so" "$tmp/c/plans/moved.md" "couldn't tell"

# One removed unit left resources and another can't be read: it moved without its state, whatever the other holds.
setup "prod/a prod/b" "prod/new"
plan prod/new plan_create 3
st prod/a state 3
touch "$tmp/c/states/prod_b.fail"
verdict "one left behind, one unreadable" 1

# Terragrunt's working copies are no units: a copy left in the base isn't a unit this pull request removes.
setup "prod/old" "prod/old _global/new"
mkdir -p "$tmp/c/base/prod/old/.terragrunt-cache/x/prod/gone" && echo x >"$tmp/c/base/prod/old/.terragrunt-cache/x/prod/gone/terragrunt.hcl"
plan _global/new plan_create 2
verdict "a .terragrunt-cache copy" 0
calls "terragrunt-cache: no state read" ""

# No units listed on one side: fail closed, not "nothing moved".
setup "" "prod/new"
plan prod/new plan_create 3
verdict "no units in the base" 2
setup "prod/old" ""
verdict "no units in the head" 2

# A missing directory is an error, not a pass.
setup "prod/old" "prod/new"
rm -rf "$tmp/c/plans"
verdict "no plans directory" 2

echo "test-tf-plan-moved-units.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

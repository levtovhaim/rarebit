#!/usr/bin/env bash
# The plan job's check for a unit that moved without its state (.github/workflows/_tf-plan.yml, ADR 0173).
#
# A unit's state key is its path (infra/live/root.hcl), so a unit moved or renamed in a pull request reads an
# empty state at its new key and plans to create all its resources again, while they still exist under the
# old key. This fails when both are true in one pull request:
#   - a unit the pull request adds plans to create everything, on a state with no managed resource;
#   - a unit the pull request removes still has managed resources in its state (read with the base's code).
# After the runbook's move (docs/runbooks/terraform-state.md → Move or rename a unit), the new unit plans
# `No changes`, so this passes; so does a move of a unit whose resources are all destroyed (prod while it's
# down), and a new unit in a pull request that removes none. A unit with private state (ADR 0042) can't be
# checked: when one is added or removed together with another unit, the comment asks to check by hand.
# It catches a mistake; the pull request's author controls this job, so a hostile one can switch it off.
#
# Usage: tf-plan-moved-units.sh <plans dir> <base infra/live> <head infra/live>
#   <plans dir>         the plan job's: <unit with / as _>.json for each unit planned (`terragrunt show -json`)
#   PRIVATE_UNITS       the head's private-state units, one per line: not planned, so not checked
#   BASE_PRIVATE_UNITS  the base's: a removed one's state is denied to the plan role, so it isn't read
#   TERRAGRUNT          the command that reads a removed unit's state (default terragrunt; the tests use a stub)
# Writes <plans dir>/moved.md for the comment when there's something to say.
# Exit 0: no unit moved without its state; 1: one did; 2: the check couldn't tell (fails closed).
set -uo pipefail

plans=${1:?plans dir}
base=${2:?base infra/live}
head=${3:?head infra/live}
tg=${TERRAGRUNT:-terragrunt}
runbook='docs/runbooks/terraform-state.md → Move or rename a unit'
note="$plans/moved.md"

for d in "$plans" "$base" "$head"; do
  [ -d "$d" ] || { echo "::error::tf-plan-moved-units.sh: no directory $d"; exit 2; }
done
rm -f "$note"

units() {
  (cd "$1" && find . -name terragrunt.hcl -not -path '*/.terragrunt-cache/*' -printf '%h\n') | sed 's|^\./||' | sort -u
}
in_list() { [ -n "$2" ] && grep -qxF -- "$1" <<<"$2"; }
cant_tell() {
  echo "::error::$1"
  printf "**The moved-unit check couldn't tell:** %s. The job's log says more. If a unit moved, move its state first (%s).\n\n" "$1" "$runbook" >>"$note"
}

# Exactly one document as `terraform show -json` writes it (a state or a plan), else an error; and its
# managed resources, in the root module and every child module (data sources don't count).
one='if length == 1 and (.[0] | type == "object" and has("format_version")) then .[0] else error("not one terraform show -json document") end'
managed='[(. // {}) | recurse(.child_modules[]?) | .resources[]? | select(.mode == "managed")] | length'

if ! base_units="$(units "$base")" || ! head_units="$(units "$head")" || [ -z "$base_units" ] || [ -z "$head_units" ]; then
  echo "::error::no units listed under $base or $head: the check can't tell what moved"
  exit 2
fi
added="$(comm -13 <(echo "$base_units") <(echo "$head_units"))"
removed="$(comm -23 <(echo "$base_units") <(echo "$head_units"))"
if [ -z "$added" ] || [ -z "$removed" ]; then
  echo "No unit moved: this pull request doesn't both add a unit and remove one."
  exit 0
fi

# Units this role can't see: an added one isn't planned, a removed one's state can't be read.
hidden=()
while IFS= read -r unit; do in_list "$unit" "${PRIVATE_UNITS:-}" && hidden+=("added: $unit"); done <<<"$added"
while IFS= read -r unit; do in_list "$unit" "${BASE_PRIVATE_UNITS:-}" && hidden+=("removed: $unit"); done <<<"$removed"
if [ "${#hidden[@]}" -gt 0 ]; then
  {
    echo "**Check by hand that no unit moved without its state.** This pull request adds and removes units, and these have private state (ADR 0042), which the plan role can't read:"
    echo
    for u in "${hidden[@]}"; do echo "- ${u%%: *}, private state: \`${u#*: }\`"; done
    echo
    echo "If one moved, move its state first ($runbook)."
    echo
  } >>"$note"
  for u in "${hidden[@]}"; do echo "::warning::${u#*: }: ${u%%: *}, with private state (ADR 0042): check by hand that no unit moved without its state ($runbook)"; done
fi

# The added units that plan to create everything on a state with no managed resource.
fresh=()
while IFS= read -r unit; do
  in_list "$unit" "${PRIVATE_UNITS:-}" && continue
  plan="$plans/${unit//\//_}.json"
  if [ ! -s "$plan" ]; then
    echo "$unit: no plan (it failed, and fails the job on its own)"
    continue
  fi
  # On a state with no managed resource, everything the plan does is a create.
  if ! creates="$(jq -s "$one | if (.prior_state.values.root_module | $managed) == 0
      then [.resource_changes[]? | select(.mode == \"managed\" and .change.actions == [\"create\"])] | length
      else 0 end" "$plan")"; then
    cant_tell "$unit: its plan isn't one JSON document"
    exit 2
  fi
  [ "$creates" -gt 0 ] && fresh+=("$unit ($creates to add)")
done <<<"$added"
if [ "${#fresh[@]}" -eq 0 ]; then
  echo "No added unit plans to create everything on an empty state."
  exit 0
fi

# The removed units whose state still holds managed resources, read with the base's code.
left=()
unknown=0
while IFS= read -r unit; do
  in_list "$unit" "${BASE_PRIVATE_UNITS:-}" && continue
  if ! state="$(cd "$base/$unit" && "$tg" show -json)"; then
    cant_tell "$unit: removed by this pull request, and its state couldn't be read to see whether it still holds resources"
    unknown=1
    continue
  fi
  if ! count="$(jq -s "$one | .values.root_module | $managed" <<<"$state")"; then
    cant_tell "$unit: removed by this pull request, and its state isn't one JSON document"
    unknown=1
    continue
  fi
  [ "$count" -gt 0 ] && left+=("$unit ($count resources)")
done <<<"$removed"

if [ "${#left[@]}" -gt 0 ]; then
  {
    echo "**A unit moved without its state.** A unit's state key is its path, so these resources would be created a second time, while the old ones stay under the old key, unmanaged:"
    echo
    for u in "${fresh[@]}"; do echo "- added, plans to create everything on an empty state: \`$u\`"; done
    for u in "${left[@]}"; do echo "- removed, its state still holds resources: \`$u\`"; done
    echo
    echo "Move the state first ($runbook): then the new unit plans \`No changes\`. Don't apply this plan. If the removed unit wasn't moved, destroy its resources before removing it."
    echo
  } >>"$note"
  for u in "${fresh[@]}"; do echo "::error::added unit $u plans to create everything on an empty state"; done
  for u in "${left[@]}"; do echo "::error::removed unit $u still holds resources in its state: move the state first ($runbook)"; done
  exit 1
fi
[ "$unknown" -eq 0 ] || exit 2
echo "The removed units' states hold no managed resource: nothing is left behind."

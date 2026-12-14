#!/usr/bin/env bash
# Tests for ci/tf-plan-redact.jq, run by make check (the ci-tests hook): every value `terraform show -json`
# marks sensitive is hidden before the plan artifact leaves the job, and nothing else changes (ADR 0179).
# The documents follow Terraform's JSON output format; S1…S15 are the sensitive values, keep-* the others.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
filter="$here/tf-plan-redact.jq"
# As _tf-plan.yml runs it: -e fails when there's no output at all.
redact() { jq -e -c -f "$filter" "$@"; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}
ok() { pass=$((pass + 1)); }

# A plan with a mark of every kind, at the root and in a child module.
cat >"$tmp/plan.json" <<'JSON'
{
  "format_version": "1.2",
  "terraform_version": "1.17.2",
  "variables": {
    "db_password": {"value": "S1"},
    "region": {"value": "keep-region"},
    "big": {"value": 123456789012345678901234567890}
  },
  "planned_values": {
    "outputs": {
      "token": {"sensitive": true, "value": "S2"},
      "name": {"sensitive": false, "value": "keep-name"}
    },
    "root_module": {
      "resources": [
        {"address": "x.a", "mode": "managed", "type": "x", "name": "a",
         "values": {"password": "S3", "tags": {"Name": "keep-tag", "secret": "S4"}, "list": ["keep-0", "S5"], "gone": null},
         "sensitive_values": {"password": true, "tags": {"secret": true}, "list": [false, true], "gone": true, "missing": true}}
      ],
      "child_modules": [
        {"address": "module.m", "resources": [
          {"address": "module.m.x.b", "mode": "managed", "type": "x", "name": "b",
           "values": {"key": "S6", "size": "keep-size"}, "sensitive_values": {"key": true}}
        ]}
      ]
    }
  },
  "prior_state": {
    "format_version": "1.0",
    "values": {
      "outputs": {"token": {"sensitive": true, "value": "S2", "type": "string"}},
      "root_module": {"resources": [
        {"address": "data.y.c", "mode": "data", "type": "y", "name": "c",
         "values": {"value": "S7", "id": "keep-id"}, "sensitive_values": {"value": true}}
      ]}
    }
  },
  "resource_changes": [
    {"address": "x.a", "change": {"actions": ["update"],
      "before": {"password": "S8", "size": "keep-before"}, "after": {"password": "S3", "size": "keep-after"},
      "before_sensitive": {"password": true}, "after_sensitive": {"password": true}, "after_unknown": {}}},
    {"address": "x.d", "change": {"actions": ["create"],
      "before": null, "after": {"whole": "S9"}, "before_sensitive": false, "after_sensitive": true}},
    {"address": "x.e", "change": {"actions": ["update"],
      "before": {"pw": "S12", "size": "keep-was"}, "after": {"pw": "S13", "size": "keep-now"},
      "before_sensitive": false, "after_sensitive": {"pw": true}}},
    {"address": "x.f", "change": {"actions": ["update"],
      "before": {"blob": "S14"}, "after": {"blob": "S14"},
      "before_sensitive": {"blob": {"k": true}}, "after_sensitive": {"blob": {"k": true}}}}
  ],
  "action_invocations": [
    {"address": "action.x.y", "config_values": {"payload": "S10", "name": "keep-action"}, "config_sensitive": {"payload": true}}
  ],
  "deferred_action_invocations": [
    {"reason": "unknown", "action_invocation": {"address": "action.x.z", "config_values": {"token": "S11"}, "config_sensitive": {"token": true}}}
  ],
  "deferred_changes": [
    {"reason": "unknown", "resource_change": {"address": "x.g", "change": {"actions": ["create"],
      "before": null, "after": {"key": "S15"}, "before_sensitive": false, "after_sensitive": {"key": true}}}}
  ],
  "resource_drift": [
    {"address": "x.a", "change": {"actions": ["update"],
      "before": {"password": "S8"}, "after": {"password": "S3"},
      "before_sensitive": {"password": true}, "after_sensitive": {"password": true}}}
  ],
  "output_changes": {
    "token": {"actions": ["no-op"], "before": "S2", "after": "S2", "before_sensitive": true, "after_sensitive": true},
    "name": {"actions": ["no-op"], "before": "keep-name", "after": "keep-name", "before_sensitive": false, "after_sensitive": false}
  },
  "configuration": {"root_module": {"variables": {
    "db_password": {"sensitive": true},
    "region": {"default": "keep-default"},
    "big": {}
  }}},
  "checks": [{"address": {"kind": "resource"}, "status": "fail", "instances": [{"problems": [{"message": "S1 is wrong"}]}]}]
}
JSON

if ! redact "$tmp/plan.json" >"$tmp/out.json" 2>"$tmp/err"; then
  bad "the filter failed on the sample plan: $(cat "$tmp/err")"
else
  ok
  for s in S1 S2 S3 S4 S5 S6 S7 S8 S9 S10 S11 S12 S13 S14 S15; do
    if grep -q "\"$s\"\\|$s is" "$tmp/out.json"; then bad "$s is still in the output"; else ok; fi
  done
  for k in keep-region keep-name keep-tag keep-0 keep-size keep-id keep-before keep-after keep-default keep-was keep-now keep-action; do
    if grep -q "\"$k\"" "$tmp/out.json"; then ok; else bad "$k was removed or changed"; fi
  done
  # each kind of mark puts the placeholder where the value was, and nothing else moves
  check() { # check <description> <jq expression that must be true on the output>
    if jq -e "$2" "$tmp/out.json" >/dev/null 2>&1; then ok; else bad "$1"; fi
  }
  h='"(sensitive value)"'
  check "a sensitive variable" ".variables.db_password.value == $h and .variables.region.value == \"keep-region\""
  check "a big number kept as written" '.variables.big.value == 123456789012345678901234567890'
  check "a sensitive output" ".planned_values.outputs.token.value == $h and .prior_state.values.outputs.token.value == $h"
  check "a resource's marked leaves" "(.planned_values.root_module.resources[0].values | .password == $h and .tags.secret == $h and .tags.Name == \"keep-tag\" and .list == [\"keep-0\", $h])"
  check "null stays null" '.planned_values.root_module.resources[0].values.gone == null'
  check "a mark for a missing key adds nothing" '(.planned_values.root_module.resources[0].values | has("missing")) | not'
  check "a child module's resource" ".planned_values.root_module.child_modules[0].resources[0].values.key == $h"
  check "a data source in the prior state" ".prior_state.values.root_module.resources[0].values.value == $h"
  check "a change's before and after" ".resource_changes[0].change.before.password == $h and .resource_changes[0].change.after.password == $h"
  check "a whole value marked true" ".resource_changes[1].change.after == $h and .resource_changes[1].change.before == null"
  check "drift" ".resource_drift[0].change.before.password == $h"
  check "a value that becomes sensitive: both sides" ".resource_changes[2].change.before.pw == $h and .resource_changes[2].change.after.pw == $h and .resource_changes[2].change.before.size == \"keep-was\""
  check "a mark shaped unlike its value hides the whole value" ".resource_changes[3].change.before.blob == $h"
  check "an action's config" ".action_invocations[0].config_values.payload == $h and .action_invocations[0].config_values.name == \"keep-action\""
  check "a deferred action's config" ".deferred_action_invocations[0].action_invocation.config_values.token == $h"
  check "a deferred change" ".deferred_changes[0].resource_change.change.after.key == $h"
  check "an output change" ".output_changes.token.before == $h and .output_changes.name.after == \"keep-name\""
  check "checks dropped" 'has("checks") | not'
  check "the marks themselves kept" '.planned_values.root_module.resources[0].sensitive_values.password == true'
fi

# A plan with no marks comes out the same, but for checks.
cat >"$tmp/plain.json" <<'JSON'
{"format_version": "1.2", "variables": {"a": {"value": "x"}},
 "planned_values": {"root_module": {"resources": [{"address": "x.a", "values": {"n": 1, "s": "y"}, "sensitive_values": {}}]}},
 "resource_changes": [{"address": "x.a", "change": {"actions": ["create"], "before": null, "after": {"n": 1},
   "before_sensitive": false, "after_sensitive": {}}}],
 "configuration": {"root_module": {"variables": {"a": {}}}}}
JSON
if diff <(jq -S . "$tmp/plain.json") <(redact "$tmp/plain.json" | jq -S .) >/dev/null; then ok; else bad "a plan with no marks changed"; fi

# Anything else fails: the plan step then fails, and nothing is uploaded.
not_a_plan() { # not_a_plan <description> <input>
  if printf '%s' "$2" | redact >/dev/null 2>&1; then bad "accepted $1"; else ok; fi
}
not_a_plan "an object without format_version" '{"variables": {}}'
not_a_plan "an array" '[{"format_version": "1.2"}]'
not_a_plan "not JSON" 'Error: the plan failed'
not_a_plan "empty input" ''
not_a_plan "a field this filter hasn't reviewed" '{"format_version": "1.2", "new_field": {"x": "S1"}}'
# that error names the field, never a value: it goes to the job's public log
err="$(printf '%s' '{"format_version": "1.2", "new_field": {"x": "S1"}}' | redact 2>&1 >/dev/null)"
case "$err" in
  *S1*) bad "the error quotes a value: $err" ;;
  *new_field*) ok ;;
  *) bad "the error doesn't name the field: $err" ;;
esac

echo "tf-plan-redact tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

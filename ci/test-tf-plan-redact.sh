#!/usr/bin/env bash
# Tests for ci/tf-plan-redact.jq, run by make check (the ci-tests hook): every value `terraform show -json`
# marks sensitive is hidden before the plan artifact leaves the job, and nothing else changes (ADR 0179).
# The documents follow Terraform's JSON output format; S1…S15 and C1…C14 are the sensitive values, keep-* the
# others.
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

# `configuration` holds the code's literals, and some are of marked values; C1…C14 are those.
cat >"$tmp/config.json" <<'JSON'
{
  "format_version": "1.2",
  "variables": {"db_password": {"value": "C1"}, "region": {"value": "keep-region"}},
  "planned_values": {"root_module": {
    "resources": [
      {"address": "x.a", "mode": "managed", "type": "x", "name": "a",
       "values": {"password": "C6", "size": "keep-size", "tags": {"Name": "keep-tag", "secret": "C7"}, "block": [{"pw": "C12", "n": "keep-n"}],
         "settings": {"sensitive": true, "default": "keep-setting"}},
       "sensitive_values": {"password": true, "tags": {"secret": true}, "block": [{"pw": true}]}}
    ],
    "child_modules": [{"address": "module.m", "resources": [
      {"address": "module.m.x.b", "mode": "managed", "type": "x", "name": "b",
       "values": {"key": "C8", "size": "keep-size-b"}, "sensitive_values": {"key": true}}
    ]}]
  }},
  "prior_state": {"format_version": "1.0", "values": {"root_module": {"resources": [
    {"address": "data.y.c", "mode": "data", "type": "y", "name": "c",
     "values": {"value": "C9", "id": "keep-id"}, "sensitive_values": {"value": true}}
  ]}}},
  "resource_changes": [
    {"address": "data.w.r", "mode": "data", "type": "w", "name": "r", "change": {"actions": ["read"],
      "before": null, "after": {"secret": "C11"}, "before_sensitive": false, "after_sensitive": {"secret": true}}}
  ],
  "deferred_changes": [
    {"reason": "unknown", "resource_change": {"address": "z.g", "mode": "managed", "type": "z", "name": "g",
      "change": {"actions": ["create"], "before": null, "after": {"key": "C10"}, "before_sensitive": false, "after_sensitive": {"key": true}}}}
  ],
  "configuration": {
    "provider_config": {"x": {"name": "x", "full_name": "registry.terraform.io/hashicorp/x",
      "expressions": {"region": {"constant_value": "keep-provider"}}}},
    "root_module": {
      "variables": {
        "db_password": {"sensitive": true, "default": "C1"},
        "region": {"default": "keep-default"},
        "no_default": {"sensitive": true}
      },
      "outputs": {
        "token": {"sensitive": true, "expression": {"constant_value": "C4"}},
        "from_var": {"sensitive": true, "expression": {"references": ["var.db_password"]}},
        "name": {"expression": {"constant_value": "keep-output"}}
      },
      "resources": [
        {"address": "x.a", "mode": "managed", "type": "x", "name": "a", "provider_config_key": "x", "schema_version": 0,
         "expressions": {"password": {"constant_value": "C6"}, "size": {"constant_value": "keep-size"},
           "tags": {"constant_value": {"Name": "keep-tag", "secret": "C7"}},
           "block": [{"pw": {"constant_value": "C12"}, "n": {"constant_value": "keep-n"}}]}},
        {"address": "x.r", "mode": "managed", "type": "x", "name": "r",
         "expressions": {"password": {"references": ["var.db_password"]}}},
        {"address": "data.y.c", "mode": "data", "type": "y", "name": "c",
         "expressions": {"value": {"constant_value": "C9"}, "id": {"constant_value": "keep-id"}}},
        {"address": "z.g", "mode": "managed", "type": "z", "name": "g", "expressions": {"key": {"constant_value": "C10"}}},
        {"address": "data.w.r", "mode": "data", "type": "w", "name": "r", "expressions": {"secret": {"constant_value": "C11"}}}
      ],
      "module_calls": {"m": {"source": "./m",
        "expressions": {"key": {"constant_value": "C3"}, "size": {"constant_value": "keep-passed"},
          "token": {"references": ["var.db_password"]}},
        "module": {
          "variables": {"key": {"sensitive": true, "default": "C2"}, "size": {"default": "keep-module-default"},
            "token": {"sensitive": true}},
          "outputs": {"secret": {"sensitive": true, "expression": {"constant_value": "C5"}}},
          "module_calls": {"n": {"source": "./n", "expressions": {"pw": {"constant_value": "C13"}},
            "module": {"variables": {"pw": {"sensitive": true, "default": "C14"}}}}},
          "resources": [
            {"address": "x.b", "mode": "managed", "type": "x", "name": "b",
             "expressions": {"key": {"constant_value": "C8"}, "size": {"constant_value": "keep-size-b"}}}
          ]
        }}}
    }
  }
}
JSON

if ! redact "$tmp/config.json" >"$tmp/config-out.json" 2>"$tmp/err"; then
  bad "the filter failed on the configuration sample: $(cat "$tmp/err")"
else
  ok
  for s in C1 C2 C3 C4 C5 C6 C7 C8 C9 C10 C11 C12 C13 C14; do
    if grep -q "\"$s\"" "$tmp/config-out.json"; then bad "$s is still in the output"; else ok; fi
  done
  for k in keep-region keep-default keep-output keep-passed keep-module-default keep-size keep-size-b keep-id keep-provider keep-setting; do
    if grep -q "\"$k\"" "$tmp/config-out.json"; then ok; else bad "$k was removed or changed"; fi
  done
  conf() { # conf <description> <jq expression that must be true on the output's configuration.root_module>
    if jq -e ".configuration.root_module | $2" "$tmp/config-out.json" >/dev/null 2>&1; then ok; else bad "$1"; fi
  }
  h='"(sensitive value)"'
  conf "a sensitive variable's default" ".variables.db_password.default == $h and .variables.region.default == \"keep-default\""
  conf "a sensitive variable with no default gets none" '.variables.no_default | has("default") | not'
  conf "a module's sensitive variable's default" ".module_calls.m.module.variables | .key.default == $h and .size.default == \"keep-module-default\""
  conf "a module call's literal for a sensitive input" ".module_calls.m.expressions | .key.constant_value == $h and .size.constant_value == \"keep-passed\" and .token.references == [\"var.db_password\"]"
  conf "a sensitive output's literal" ".outputs | .token.expression.constant_value == $h and .from_var.expression.references == [\"var.db_password\"] and .name.expression.constant_value == \"keep-output\""
  conf "a module's sensitive output's literal" ".module_calls.m.module.outputs.secret.expression.constant_value == $h"
  conf "a module two calls down" ".module_calls.m.module.module_calls.n | .expressions.pw.constant_value == $h and .module.variables.pw.default == $h"
  conf "an argument its provider marks" ".resources[0].expressions | .password.constant_value == $h and .size.constant_value == \"keep-size\""
  conf "a literal partly marked, hidden whole" ".resources[0].expressions | .tags.constant_value == $h and .block[0].pw.constant_value == $h"
  conf "a reference stays" '.resources[1].expressions.password.references == ["var.db_password"]'
  conf "a type marked in another module" ".module_calls.m.module.resources[0].expressions | .key.constant_value == $h and .size.constant_value == \"keep-size-b\""
  conf "a type marked in the prior state" ".resources[2].expressions | .value.constant_value == $h and .id.constant_value == \"keep-id\""
  conf "a type marked in a deferred change" ".resources[3].expressions.key.constant_value == $h"
  conf "a type marked in a change" ".resources[4].expressions.secret.constant_value == $h"
  if jq -e '.configuration.provider_config.x.expressions.region.constant_value == "keep-provider"' "$tmp/config-out.json" >/dev/null 2>&1; then
    ok
  else
    bad "a provider block's literal changed"
  fi
fi

# A plan with no marks comes out the same, but for checks.
cat >"$tmp/plain.json" <<'JSON'
{"format_version": "1.2", "variables": {"a": {"value": "x"}},
 "planned_values": {"root_module": {"resources": [{"address": "x.a", "mode": "managed", "type": "x", "name": "a",
   "values": {"n": 1, "s": "y"}, "sensitive_values": {}}]}},
 "resource_changes": [{"address": "x.a", "mode": "managed", "type": "x", "name": "a", "change": {"actions": ["create"],
   "before": null, "after": {"n": 1}, "before_sensitive": false, "after_sensitive": {}}}],
 "configuration": {"root_module": {"variables": {"a": {"default": "d"}},
   "outputs": {"o": {"expression": {"constant_value": "v"}}},
   "resources": [{"address": "x.a", "mode": "managed", "type": "x", "name": "a",
     "expressions": {"n": {"constant_value": 1}, "s": {"constant_value": "y"}}}],
   "module_calls": {"m": {"source": "./m", "expressions": {"p": {"constant_value": "q"}},
     "module": {"variables": {"p": {}}}}}}}}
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
# and so does a part of `configuration` the filter hasn't reviewed
not_a_plan "a configuration that isn't an object" '{"format_version": "1.2", "configuration": "S1"}'
not_a_plan "a configuration field" '{"format_version": "1.2", "configuration": {"new_part": {"x": "S1"}}}'
not_a_plan "a root module field" '{"format_version": "1.2", "configuration": {"root_module": {"actions": [{"x": "S1"}]}}}'
not_a_plan "a field of a module, called from a module" \
  '{"format_version": "1.2", "configuration": {"root_module": {"module_calls": {"a": {"module": {"module_calls": {"b": {"module": {"actions": [{"x": "S1"}]}}}}}}}}}'
not_a_plan "a resource mode" \
  '{"format_version": "1.2", "configuration": {"root_module": {"resources": [{"mode": "list", "type": "x", "expressions": {"x": {"constant_value": "S1"}}}]}}}'
not_a_plan "a resource field" \
  '{"format_version": "1.2", "configuration": {"root_module": {"resources": [{"mode": "managed", "type": "x", "new_part": {"x": {"constant_value": "S1"}}}]}}}'
not_a_plan "a module call field" \
  '{"format_version": "1.2", "configuration": {"root_module": {"module_calls": {"m": {"source": "./m", "new_part": {"constant_value": "S1"}}}}}}'
not_a_plan "an output field" '{"format_version": "1.2", "configuration": {"root_module": {"outputs": {"o": {"new_part": "S1"}}}}}'
not_a_plan "a variable field" '{"format_version": "1.2", "configuration": {"root_module": {"variables": {"v": {"new_part": "S1"}}}}}'
not_a_plan "a root module that isn't an object" '{"format_version": "1.2", "configuration": {"root_module": ["S1"]}}'
not_a_plan "module calls in a list" \
  '{"format_version": "1.2", "configuration": {"root_module": {"module_calls": [{"expressions": {"x": {"constant_value": "S1"}}}]}}}'
not_a_plan "a resource that isn't an object" '{"format_version": "1.2", "configuration": {"root_module": {"resources": ["S1"]}}}'
not_a_plan "a variable that isn't an object" '{"format_version": "1.2", "configuration": {"root_module": {"variables": {"v": "S1"}}}}'
# each of those errors names the field, never a value: it goes to the job's public log
names_the_field() { # names_the_field <field> <input>
  local err
  err="$(printf '%s' "$2" | redact 2>&1 >/dev/null)"
  case "$err" in
    *S1*) bad "the error quotes a value: $err" ;;
    *"$1"*) ok ;;
    *) bad "the error doesn't name $1: $err" ;;
  esac
}
names_the_field new_field '{"format_version": "1.2", "new_field": {"x": "S1"}}'
names_the_field "isn't an object" '{"format_version": "1.2", "configuration": "S1"}'
names_the_field new_part '{"format_version": "1.2", "configuration": {"new_part": {"x": "S1"}}}'
names_the_field actions '{"format_version": "1.2", "configuration": {"root_module": {"actions": [{"x": "S1"}]}}}'
names_the_field list \
  '{"format_version": "1.2", "configuration": {"root_module": {"resources": [{"mode": "list", "type": "x", "expressions": {"x": {"constant_value": "S1"}}}]}}}'
names_the_field "resource fields ci/tf-plan-redact.jq hasn't reviewed: new_part" \
  '{"format_version": "1.2", "configuration": {"root_module": {"resources": [{"mode": "managed", "type": "x", "new_part": {"x": {"constant_value": "S1"}}}]}}}'
names_the_field "module call fields ci/tf-plan-redact.jq hasn't reviewed: new_part" \
  '{"format_version": "1.2", "configuration": {"root_module": {"module_calls": {"m": {"source": "./m", "new_part": {"constant_value": "S1"}}}}}}'
names_the_field "isn't shaped" '{"format_version": "1.2", "configuration": {"root_module": {"resources": ["S1"]}}}'

echo "tf-plan-redact tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

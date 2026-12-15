# Hides every value Terraform marks sensitive in `terraform show -json` output, so the plan artifact
# (_tf-plan.yml) carries none in clear (ADR 0179). The JSON holds them in clear, unlike the plan's text,
# and a public repository's artifacts can be downloaded by any signed-in GitHub user.
#
# Terraform marks them in five ways, and each is followed wherever it appears (prior state, planned values,
# resource changes and drift, output changes, deferred changes, action invocations, child modules):
# - `sensitive_values` beside a resource's `values`;
# - `before_sensitive` and `after_sensitive` beside a change's `before` and `after`: each side is masked with
#   both marks, as the plan's text masks both sides of a value that becomes or stops being sensitive;
# - `config_sensitive` beside an action invocation's `config_values`;
# - `sensitive: true` on an output, beside its `value`;
# - `sensitive = true` on a root input variable, in `configuration`, for its value under `variables`.
# A mark is `true` (the whole value) or an object or array of marks for the leaves under it; where a mark and
# its value differ in shape, the whole value is hidden if the mark holds any `true`. A hidden value becomes
# "(sensitive value)", as in the plan's text; null stays null. `checks` is dropped: no reader needs it, and
# its messages can quote values.
#
# `configuration` holds the code's literals (`constant_value`), and some sit where a declaration or a mark
# says the value is sensitive; those are hidden too, in `configuration` only (ADR 0181):
# - a variable declared sensitive, at the root or in a module: its `default`;
# - an output declared sensitive: the literal in its `expression`;
# - a module call: the literal it passes to a variable the module declares sensitive;
# - a resource or data source: the literal for an argument its type's instances mark (the marks of every
#   instance of a type, in the planned values, the prior state, the changes, the drift and the deferred
#   changes, taken together). A literal of which only a part is marked is hidden whole.
# References and every other literal stay, so the rest of what Infracost reads is the same. A literal that
# reaches a marked value only through a reference stays too, as it is in the code: a module call's literal
# for a variable the module doesn't declare sensitive, a variable's default when it isn't declared sensitive,
# a `for_each` literal read through `each.value`. So do a provider block's and a provisioner's arguments, and
# those of a type with no instance in the plan: nothing marks them.
#
# It fails closed: anything but one plan document, a top-level field not listed in `reviewed` below (a newer
# Terraform's), or a part of `configuration` the rules above haven't reviewed (a field of `configuration`, of
# a module, a resource, a module call, an output or a variable; a resource mode; a part not shaped as
# Terraform writes it), fails, naming the field, never a value; the plan step then fails before the upload.
#
# Only Terraform's marks count. The JSON holds every root input and the whole prior state of each planned unit,
# more than the text shows; a value nothing marks sensitive is in it in clear (ADR 0179). And this catches a
# mistake, not an attack: whoever writes a pull request's code controls this job (ADR 0038).

def hidden: "(sensitive value)";

def reviewed: ["format_version", "terraform_version", "variables", "planned_values", "resource_drift",
  "resource_changes", "deferred_changes", "output_changes", "action_invocations", "deferred_action_invocations",
  "prior_state", "configuration", "relevant_attributes", "checks", "timestamp", "errored", "applyable", "complete"];

def hide: if . == null then null else hidden end;

# The input with what mark $m covers hidden.
def mask($m):
  if $m == true then hide
  elif ($m | type) == "object" and type == "object" then
    reduce ($m | keys_unsorted[]) as $k (.; if has($k) then .[$k] |= mask($m[$k]) else . end)
  elif ($m | type) == "array" and type == "array" then
    reduce range(0; [($m | length), length] | min) as $i (.; .[$i] |= mask($m[$i]))
  elif ([$m | .. | select(. == true)] | length) > 0 then hide
  else . end;

def has_true: [.. | select(. == true)] | length > 0;

# Two marks together: what either covers.
def union($a; $b):
  if $a == true or $b == true then true
  elif ($a | type) == "object" and ($b | type) == "object" then
    reduce (($a + $b) | keys_unsorted[]) as $k ({}; .[$k] = union($a[$k]; $b[$k]))
  elif ($a | type) == "array" and ($b | type) == "array" then
    [range(0; [($a | length), ($b | length)] | max) as $i | union($a[$i]; $b[$i])]
  elif $a == null or $a == false then $b
  elif $b == null or $b == false then $a
  elif ([$a, $b] | has_true) then true # shaped unlike each other: one covering the whole is the safe side
  else $a end;

# A resource or data source: it has a mode and a type.
def is_named: type == "object" and (.mode | type) == "string" and (.type | type) == "string";
def named: select(is_named);

# "<mode>|<type>" → the marks of every instance of that type, read before anything is hidden.
def type_marks:
  reduce (
    ([.planned_values.root_module, .prior_state.values.root_module][] | select(type == "object")
      | recurse(.child_modules[]?) | .resources[]? | named
      | {key: "\(.mode)|\(.type)", mark: .sensitive_values}),
    ((.resource_changes[]?, .resource_drift[]?, (.deferred_changes[]? | .resource_change?)) | named
      | {key: "\(.mode)|\(.type)", mark: union(.change.before_sensitive?; .change.after_sensitive?)})
  ) as $r ({}; .[$r.key] = union(.[$r.key]; $r.mark));

# Every literal under the input: `constant_value` hidden, references kept.
def hide_literals:
  if type == "object" then (if has("constant_value") then .constant_value |= hide else . end) | map_values(hide_literals)
  elif type == "array" then map(hide_literals)
  else . end;

def redact:
  if type == "object" then
    (if has("values") and has("sensitive_values") then .sensitive_values as $s | .values |= mask($s) else . end)
    | (if has("before_sensitive") or has("after_sensitive") then
        .before_sensitive as $b | .after_sensitive as $a
        | (if has("before") then .before |= (mask($b) | mask($a)) else . end)
        | (if has("after") then .after |= (mask($a) | mask($b)) else . end)
      else . end)
    | (if has("config_values") and has("config_sensitive") then .config_sensitive as $s | .config_values |= mask($s) else . end)
    | (if .sensitive == true and has("value") then .value |= hide else . end)
    | map_values(redact)
  elif type == "array" then map(redact)
  else . end;

# What `configuration` may hold: each field and resource mode the rules below have been reviewed for, as
# Terraform 1.17 writes them (ephemeral resources aren't in it). A literal can only be in `expressions`,
# an output's `expression`, a variable's `default` and a resource's `provisioners`; the other fields are
# names, addresses, references and flags.
def config_fields: ["provider_config", "root_module"];
def module_fields: ["module_calls", "outputs", "resources", "variables"];
def resource_fields: ["address", "count_expression", "depends_on", "expressions", "for_each_expression", "mode",
  "name", "provider_config_key", "provisioners", "schema_version", "type"];
def resource_modes: ["data", "managed"];
def call_fields: ["count_expression", "depends_on", "expressions", "for_each_expression", "module", "source",
  "version_constraint"];
def output_fields: ["depends_on", "description", "ephemeral", "expression", "sensitive"];
def variable_fields: ["default", "description", "ephemeral", "nullable", "sensitive", "type"];

# Every module of `configuration`: the root module and each module call's module, at every depth.
def config_modules:
  .root_module | select(type == "object")
  | recurse(.module_calls | if type == "object" then .[] | objects | .module | objects else empty end);

def names: map(if type == "string" then . else type end) | join(", ");

# true, or an error naming what the filter hasn't reviewed (never a value: it goes to the job's public log).
def reviewed_as($what; $known):
  (unique - $known) as $new
  | if $new != [] then error("\($what) ci/tf-plan-redact.jq hasn't reviewed: \($new | names)") else true end;

def check_configuration:
  if has("configuration") | not then .
  elif (.configuration | type) != "object" then error("the plan's configuration isn't an object")
  elif (.configuration.root_module | type) | . != "object" and . != "null" then error("the plan's root module isn't an object")
  else
    select(.configuration | keys | reviewed_as("configuration fields"; config_fields))
    | [.configuration | config_modules] as $modules
    | select([$modules[]
        | (.resources | select(. != null and type != "array")),
          (.module_calls, .outputs, .variables | select(. != null and type != "object")),
          (.resources | arrays | .[] | select(type != "object")),
          (.module_calls, .outputs, .variables | objects | .[] | select(type != "object"))]
        | if length > 0 then error("a part of the plan's configuration isn't shaped as Terraform writes it") else true end)
    | select([$modules[] | keys[]] | reviewed_as("module fields"; module_fields))
    | select([$modules[] | .resources[]? | keys[]] | reviewed_as("resource fields"; resource_fields))
    | select([$modules[] | .resources[]? | .mode] | reviewed_as("resource modes"; resource_modes))
    | select([$modules[] | .module_calls[]? | keys[]] | reviewed_as("module call fields"; call_fields))
    | select([$modules[] | .outputs[]? | keys[]] | reviewed_as("output fields"; output_fields))
    | select([$modules[] | .variables[]? | keys[]] | reviewed_as("variable fields"; variable_fields))
  end;

# One module of `configuration`, with the literals its declarations and its types' marks cover hidden.
def config_module($marks):
  (if (.variables | type) == "object" then
     .variables |= map_values(if type == "object" and .sensitive == true and has("default") then .default |= hide else . end)
   else . end)
  | (if (.outputs | type) == "object" then
       .outputs |= map_values(if type == "object" and .sensitive == true and has("expression") then .expression |= hide_literals else . end)
     else . end)
  | (if (.resources | type) == "array" then
       .resources |= map(
         if is_named and (.expressions | type) == "object" then
           $marks["\(.mode)|\(.type)"] as $m
           | if ($m | type) == "object" then
               .expressions |= with_entries(if ($m[.key] | has_true) then .value |= hide_literals else . end)
             elif ($m | has_true) then .expressions |= hide_literals
             else . end
         else . end)
     else . end)
  | (if (.module_calls | type) == "object" then
       .module_calls |= map_values(
         if type == "object" then
           (.module | if type == "object" then .variables else null end | if type == "object" then . else {} end) as $v
           | (if (.expressions | type) == "object" then
                .expressions |= with_entries(
                  if ($v[.key] | type) == "object" and $v[.key].sensitive == true then .value |= hide_literals else . end)
              else . end)
           | (if (.module | type) == "object" then .module |= config_module($marks) else . end)
         else . end)
     else . end);

if type != "object" or (has("format_version") | not) then error("not terraform show -json output") else . end
| (keys - reviewed) as $new
| if $new != [] then error("plan fields ci/tf-plan-redact.jq hasn't reviewed: \($new | join(", "))") else . end
| check_configuration
| (.configuration.root_module.variables // {}) as $declared
| type_marks as $marks
| redact
| if (.configuration.root_module | type) == "object" then .configuration.root_module |= config_module($marks) else . end
| if (.variables | type) == "object" then
    .variables |= with_entries(if $declared[.key].sensitive == true then .value.value |= hide else . end)
  else . end
| del(.checks)

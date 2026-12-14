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
# It fails closed: anything but one plan document, or a top-level field not listed in `reviewed` below (a
# newer Terraform's), fails, naming the field, never a value; the plan step then fails before the upload.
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

if type != "object" or (has("format_version") | not) then error("not terraform show -json output") else . end
| (keys - reviewed) as $new
| if $new != [] then error("plan fields ci/tf-plan-redact.jq hasn't reviewed: \($new | join(", "))") else . end
| (.configuration.root_module.variables // {}) as $declared
| redact
| if (.variables | type) == "object" then
    .variables |= with_entries(if $declared[.key].sensitive == true then .value.value |= hide else . end)
  else . end
| del(.checks)

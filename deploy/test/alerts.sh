#!/usr/bin/env bash
# The alerts and Alertmanager, offline (ADR 0100). deploy/test/render.sh runs it (make deploy) with
# kube-prometheus-stack as it rendered it for an environment:
#   bash deploy/test/alerts.sh <kube-prometheus-stack's rendered manifests>
#   1. The rules in deploy/platform/alerts: each is a PrometheusRule in monitoring named after its file;
#      promtool check rules, then promtool test rules with deploy/test/alerts/*.test.yaml.
#   2. Each alert has a severity Alertmanager routes (critical: a page, warning: a ticket), a summary and a
#      description, and a runbook_url to its own section of a runbook in docs/runbooks, whose Alert(s) line
#      names it; and a unit test where it fires (at each severity it has) and one where it stays quiet.
#   3. Alertmanager's config as the chart renders it: amtool check-config, its message templates render,
#      where each kind of alert goes (amtool config routes test), and no URL in it: the Slack webhook's is a
#      secret, read from a file the optional Secret alertmanager-slack mounts.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
rules="$root/deploy/platform/alerts"
tests="$here/alerts"
runbooks="$root/docs/runbooks"
rendered="${1:?usage: alerts.sh <kube-prometheus-stack rendered manifests>}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}
ok() { pass=$((pass + 1)); }
# check <name> <command...>: passes when the command succeeds
check() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then ok; else bad "$name"; fi
}
# check_shown <name> <command...>: like check, and on a failure shows the end of what the command said
check_shown() {
  local name=$1 out
  shift
  if out="$("$@" 2>&1)"; then ok; else bad "$name"; tail -n 40 <<<"$out" | sed 's/^/    /' >&2; fi
}

for tool in promtool amtool yq jq; do
  command -v "$tool" >/dev/null || { echo "alerts.sh: needs $tool (mise install)" >&2; exit 2; }
done
[ -s "$rendered" ] || { echo "alerts.sh: $rendered is empty or missing" >&2; exit 2; }

# --- 1. The rules ------------------------------------------------------------------------------------------
# Argo CD applies every .yaml in the folder (deploy/envs/<env>/platform/alerts.yaml), and the checks read
# only those: anything else there would go out unchecked.
others="$(find "$rules" -mindepth 1 ! -name '*.yaml' -printf '%P\n')"
check "deploy/platform/alerts: .yaml files only${others:+ (not: $(tr '\n' ' ' <<<"$others"))}" test -z "$others"
mkdir -p "$tmp/rules"
files=0
for f in "$rules"/*.yaml; do
  [ -e "$f" ] || continue
  files=$((files + 1))
  name="$(basename "$f" .yaml)"
  check "alerts/$name.yaml: one PrometheusRule named $name, in monitoring" \
    test "$(yq ea -N '[.] | length' "$f") $(yq '.kind + " " + .metadata.name + " " + .metadata.namespace' "$f")" = "1 PrometheusRule $name monitoring"
  # What promtool reads: the rule groups, the PrometheusRule's spec
  yq '.spec' "$f" >"$tmp/rules/$name.yaml"
done
check "deploy/platform/alerts holds rules ($files files)" test "$files" -gt 0
check_shown "promtool check rules" promtool check rules "$tmp"/rules/*.yaml
# The tests name their rule file by its base name: run them next to the extracted rules.
cp "$tests"/*.test.yaml "$tmp/rules/"
check_shown "promtool test rules (deploy/test/alerts)" bash -c "cd '$tmp/rules' && promtool test rules *.test.yaml"

# --- 2. Each alert ------------------------------------------------------------------------------------------
# alerts: one JSON line per alerting rule
yq ea -N -o=json -I=0 '.spec.groups[].rules[] | select(has("alert"))' "$rules"/*.yaml >"$tmp/alerts.jsonl"
# The test cases: "<alertname> <severity>" for each alert a test expects to fire, "<alertname> quiet" for each
# check that expects none.
yq ea -N -o=json -I=0 '.tests[].alert_rule_test[]' "$tests"/*.test.yaml |
  jq -r 'if (.exp_alerts // [] | length) == 0 then "\(.alertname) quiet" else .alertname as $a | .exp_alerts[] | "\($a) \(.exp_labels.severity)" end' |
  sort -u >"$tmp/cases"
url_re='^https://github\.com/levtovhaim/rarebit/blob/main/docs/runbooks/([a-z0-9-]+\.md)#([a-z0-9-]+)$'
alerts=0
while IFS= read -r rule; do
  alerts=$((alerts + 1))
  a="$(jq -r '.alert' <<<"$rule")"
  severity="$(jq -r '.labels.severity // ""' <<<"$rule")"
  url="$(jq -r '.annotations.runbook_url // ""' <<<"$rule")"
  check "$a: severity critical or warning, the two Alertmanager routes (not: '$severity')" bash -c "[[ '$severity' =~ ^(critical|warning)\$ ]]"
  check "$a: a summary and a description" jq -e '(.annotations.summary // "" | length > 0) and (.annotations.description // "" | length > 0)' <<<"$rule"
  if [[ $url =~ $url_re ]]; then
    book="${BASH_REMATCH[1]}" anchor="${BASH_REMATCH[2]}"
    check "$a: its runbook_url's section is its own name (#${a,,}, not #$anchor)" test "$anchor" = "${a,,}"
    check "$a: docs/runbooks/$book has a section '### $a'" grep -qxF "### $a" "$runbooks/$book"
    check "$a: docs/runbooks/$book's Alert(s) line names it" bash -c "grep -m1 '^- \*\*Alert(s):\*\*' '$runbooks/$book' | grep -qF '\`$a\`'"
  else
    bad "$a: runbook_url is a section of a runbook in docs/runbooks on main (not: '$url')"
  fi
  check "$a: a test where it fires at severity $severity" grep -qxF "$a $severity" "$tmp/cases"
  check "$a: a test where it stays quiet" grep -qxF "$a quiet" "$tmp/cases"
done <"$tmp/alerts.jsonl"
check "the rules hold alerts ($alerts)" test "$alerts" -gt 0
# A test for an alert no rule has would pass while testing nothing (a renamed alert).
while read -r a _; do
  # shellcheck disable=SC2016 # jq's own $a, not a shell expansion
  check "deploy/test/alerts: tests $a, an alert of deploy/platform/alerts" jq -e --arg a "$a" 'select(.alert == $a)' "$tmp/alerts.jsonl"
done < <(cut -d' ' -f1 "$tmp/cases" | sort -u)

# --- 3. Alertmanager ----------------------------------------------------------------------------------------
# Its config and templates, from the Secret the chart renders for the operator
secret='select(.kind == "Secret" and .metadata.name == "alertmanager-kube-prometheus-stack-alertmanager")'
mkdir -p "$tmp/am"
for key in alertmanager.yaml rarebit.tmpl; do
  yq ea -N "$secret | .data[\"$key\"]" "$rendered" | base64 -d >"$tmp/am/$key" 2>/dev/null
  check "Alertmanager's Secret holds $key" test -s "$tmp/am/$key"
done
# (yq binds "and" looser than "|": every condition after a pipe below is in parentheses.)
am="$tmp/am/alertmanager.yaml"
# The templates as amtool can read them here, instead of the pod's path
yq -i ".templates = [\"$tmp/am/*.tmpl\"]" "$am"
check_shown "amtool check-config" amtool check-config "$am"
for t in rarebit.title rarebit.text; do
  check_shown "the message template $t renders" amtool template render --template.glob="$tmp/am/*.tmpl" --template.text="{{ template \"$t\" . }}"
done
# route_to <receiver> <label=value...>: an alert with these labels goes to that receiver, and only there
route_to() {
  local receiver=$1
  shift
  check_shown "an alert with $* goes to $receiver" amtool config routes test --config.file="$am" --verify.receivers="$receiver" "$@"
}
route_to slack alertname=GameNotReady severity=critical namespace=rarebit
route_to slack alertname=PolicyViolation severity=warning resource_namespace=rarebit
route_to slack alertname=SomethingNew # no severity at all still reaches someone
route_to null alertname=Watchdog severity=none
route_to null alertname=InfoInhibitor severity=none
route_to null alertname=CPUThrottlingHigh severity=info namespace=rarebit
route_to null alertname=GameNotReady severity=critical namespace=pr-7 # a preview pages nobody
# Every severity the rules use reaches the channel
while read -r severity; do
  route_to slack alertname=Any severity="$severity"
done < <(jq -r '.labels.severity' "$tmp/alerts.jsonl" | sort -u)
# The webhook's URL is a secret: never in the config, only a file from the optional Secret alertmanager-slack.
check "Alertmanager's config holds no URL (a webhook's is a secret)" bash -c "! grep -qiE '(https?|wss?)://' '$am'"
alertmanager='select(.kind == "Alertmanager")'
path="$(yq '.receivers[] | select(.name == "slack") | .slack_configs[0].api_url_file' "$am")"
vol="$(yq ea -N "$alertmanager | .spec.volumes[] | select(.secret.secretName == \"alertmanager-slack\" and .secret.optional == true) | .name" "$rendered")"
mount="$(yq ea -N "$alertmanager | .spec.volumeMounts[] | select(.name == \"$vol\" and .readOnly == true) | .mountPath" "$rendered")"
check "Slack's URL file ($path) is in the optional Secret alertmanager-slack, mounted read-only (at: ${mount:-nowhere})" \
  bash -c "[ -n '$vol' ] && [ -n '$mount' ] && [[ '$path' == '$mount'/* ]]"
check "every Slack receiver reads its URL from that file" \
  yq -e "[.receivers[].slack_configs[]? | ((has(\"api_url\") | not) and (.api_url_file == \"$path\"))] | all" "$am"
# Its API has no authentication: a NetworkPolicy lets in Prometheus, its own config reloader and Grafana, in
# monitoring, and nothing else (no rule without a source, none from another namespace).
policy='select(.kind == "NetworkPolicy" and .metadata.name == "kube-prometheus-stack-alertmanager")'
sources="$(yq ea -N "$policy | .spec.ingress[] | (.from // [{\"anything\": true}])[] | (to_entries | map(.key) | join(\"+\")) + \" \" + ((.podSelector.matchLabels // {}) | to_entries | map(.key + \"=\" + .value) | join(\",\"))" "$rendered" | sort -u | tr '\n' ';')"
check "Alertmanager's NetworkPolicy admits only Prometheus, its config reloader and Grafana (${sources:-no policy})" test "$sources" = \
  "podSelector app.kubernetes.io/name=alertmanager,component=config-reloader;podSelector app.kubernetes.io/name=grafana;podSelector app.kubernetes.io/name=prometheus;"
check "Alertmanager's NetworkPolicy selects its pods and limits ingress" \
  yq ea -e "$policy | ((.spec.podSelector.matchLabels[\"app.kubernetes.io/name\"] == \"alertmanager\") and ((.spec.policyTypes | join(\",\")) == \"Ingress\"))" "$rendered"
# Routes from this config only: an AlertmanagerConfig anywhere else can't add a receiver (ADR 0100).
check "Alertmanager reads AlertmanagerConfigs from monitoring only" \
  yq ea -e "$alertmanager | .spec.alertmanagerConfigNamespaceSelector | (((.matchLabels | length) == 1) and (.matchLabels[\"kubernetes.io/metadata.name\"] == \"monitoring\") and (has(\"matchExpressions\") | not))" "$rendered"

echo "alerts tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

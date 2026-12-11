#!/usr/bin/env bash
# Argo CD's sync accounts, offline (ADR 0156). deploy/test/render.sh runs it (make deploy) with Argo CD's chart as
# it rendered it, a list of every project's renders, and the files that hold the AppProjects:
#   bash deploy/test/sync-accounts.sh <argo-cd render> <list> <AppProject file>...
# Each line of <list> is "<project> <rendered file>", or "<project> +namespaces" for a project with an Application
# Argo CD creates the namespace of (CreateNamespace). It checks:
#   1. Impersonation is on (argocd-cm), and every AppProject but default names its own account,
#      argocd:argocd-sync-<project>, for the cluster's own API and every namespace; default names none.
#   2. Each account, its role and its binding are in the chart, and nothing else of their names: root's role is
#      a Role in argocd, where root's Applications go; every other project's a ClusterRole. No token is mounted,
#      no workload runs as one, and nothing else binds one.
#   3. Each role's rules: no wildcard, no URL. The verbs a sync uses (get, list, watch, create, update, patch,
#      delete) on exactly the kinds that project's renders hold (render.sh renders each chart as Argo CD does: with its
#      crds/ folder, and the environment's CRDs served), Helm's hooks included, tests not (Argo CD runs
#      none). bind and escalate only by name, on exactly the roles those renders make (escalate) and refer to
#      (bind): RBAC checks escalate against the name a request carries, which a server-side apply always does.
#      Only platform's are on any name: its add-ons make the cluster's controllers' roles, too many to list.
# Prints what's wrong; exits 1 when anything is.
set -euo pipefail

argocd=${1:?usage: sync-accounts.sh <argo-cd render> <list> <AppProject file>...}
list=${2:?usage: sync-accounts.sh <argo-cd render> <list> <AppProject file>...}
shift 2
[ "$#" -gt 0 ] || { echo "sync-accounts.sh: no AppProject file" >&2; exit 2; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail=0
problem() {
  echo "FAIL: $*"
  fail=1
}
# differ <what> <wanted> <got>: a problem with the lines only one side has
differ() {
  [ "$2" = "$3" ] || problem "$1 (- wanted, + got): $(diff <(printf '%s\n' "$2") <(printf '%s\n' "$3") | sed -n 's/^</-/p; s/^>/+/p' | paste -sd';' -)"
}

mapfile -t projects < <(yq ea -N 'select(.kind == "AppProject" and .metadata.name != "default") | .metadata.name' "$@" | LC_ALL=C sort -u)
[ "${#projects[@]}" -gt 0 ] || problem "no AppProject but default in: $*"

# 1. On, and one account per project.
[ "$(yq ea -N 'select(.kind == "ConfigMap" and .metadata.name == "argocd-cm") | .data["application.sync.impersonation.enabled"]' "$argocd")" = true ] ||
  problem 'argocd-cm: application.sync.impersonation.enabled is not "true"'
# shellcheck disable=SC2016 # jq's own syntax
got="$(yq ea -N -o=json -I=0 'select(.kind == "AppProject")' "$@" |
  jq -r '.metadata.name as $p | .spec.destinationServiceAccounts[]? | "\($p) \(.server) \(.namespace) \(.defaultServiceAccount)"' | LC_ALL=C sort)"
want="$(for p in "${projects[@]}"; do echo "$p https://kubernetes.default.svc * argocd:argocd-sync-$p"; done | LC_ALL=C sort)"
differ "each AppProject's destinationServiceAccounts" "$want" "$got"

# 2. The accounts, roles and bindings.
# shellcheck disable=SC2016 # jq's own syntax
got="$(yq ea -N -o=json -I=0 'select((.metadata.name // "") | test("^argocd-sync-"))' "$argocd" | jq -r '
  (if .metadata.namespace then .metadata.namespace + "/" else "" end) as $ns |
  if .kind == "ServiceAccount" then "ServiceAccount \($ns)\(.metadata.name) automount=\(.automountServiceAccountToken)"
  elif .kind == "RoleBinding" or .kind == "ClusterRoleBinding" then
    "\(.kind) \($ns)\(.metadata.name) -> \(.roleRef.kind)/\(.roleRef.name) <- \([.subjects[]? | "\(.kind) \(.namespace // "")/\(.name)"] | join(", "))"
  else "\(.kind) \($ns)\(.metadata.name)" end' | LC_ALL=C sort)"
want="$(for p in "${projects[@]}"; do
  a="argocd-sync-$p"
  echo "ServiceAccount argocd/$a automount=false"
  if [ "$p" = root ]; then
    echo "Role argocd/$a"
    echo "RoleBinding argocd/$a -> Role/$a <- ServiceAccount argocd/$a"
  else
    echo "ClusterRole $a"
    echo "ClusterRoleBinding $a -> ClusterRole/$a <- ServiceAccount argocd/$a"
  fi
done | LC_ALL=C sort)"
differ "the sync accounts, their roles and bindings in Argo CD's chart" "$want" "$got"
# Every object of every render, as one JSON line each with its project: a List's items one by one, as Argo CD
# applies them, and Helm's tests left out (Argo CD runs none).
while read -r p f; do
  [ -n "$p" ] || continue
  if [ "$f" = +namespaces ]; then
    printf '{"p":"%s","o":{"apiVersion":"v1","kind":"Namespace","metadata":{"name":""}}}\n' "$p"
    continue
  fi
  [ -s "$f" ] || { problem "project $p: rendered file missing or empty: $f"; continue; }
  # shellcheck disable=SC2016 # jq's own syntax
  yq ea -N -o=json -I=0 'select(.kind != null)' "$f" | jq -c --arg p "$p" '(if .kind == "List" then .items[] else . end) |
    select(((.metadata.annotations["helm.sh/hook"] // "") | test("test")) | not) | {p: $p, o: .}'
done <"$list" >"$tmp/objects.json"
[ -s "$tmp/objects.json" ] || problem "no rendered object in $list"
yq ea -N -o=json -I=0 'select(.kind != null)' "$argocd" | jq -c '{p: "", o: .}' >"$tmp/argocd.json"
# shellcheck disable=SC2016 # jq's own syntax
others="$(jq -r '.o | select((.kind == "RoleBinding" or .kind == "ClusterRoleBinding") and
  ([.subjects[]? | select((.name // "") | test("^argocd-sync-"))] | length > 0)) | "\(.kind) \(.metadata.name)"' "$tmp/objects.json" | LC_ALL=C sort -u | paste -sd, -)"
[ -z "$others" ] || problem "a render binds a sync account: $others"
# shellcheck disable=SC2016 # jq's own syntax
users="$(jq -r '.o | select([.. | objects | .serviceAccountName? | strings] | any(test("^argocd-sync-"))) | "\(.kind) \(.metadata.name)"' \
  "$tmp/argocd.json" "$tmp/objects.json" | LC_ALL=C sort -u | paste -sd, -)"
[ -z "$users" ] || problem "a workload runs as a sync account: $users"

# 3. The rules, against the renders. Each object a project's Applications sync, as group/plural (a kind's plural:
#    lower case, y to ies, s, x, ch and sh take es, IngressClassParams is its own).
yq ea -N -o=json -I=0 'select((.kind == "Role" or .kind == "ClusterRole") and ((.metadata.name // "") | test("^argocd-sync-")))' "$argocd" >"$tmp/roles.json"
# shellcheck disable=SC2016 # jq's own syntax
jq -n -r --slurpfile objects "$tmp/objects.json" --slurpfile roles "$tmp/roles.json" '
  ($objects | map({p, v: .o.apiVersion, k: .o.kind, n: (.o.metadata.name // ""), rk: (.o.roleRef.kind // ""), rn: (.o.roleRef.name // "")})) as $objects |
  def plural: ascii_downcase | if . == "ingressclassparams" then . elif test("y$") then sub("y$"; "ies")
    elif test("(s|x|ch|sh)$") then . + "es" else . + "s" end;
  def group: if (.v | contains("/")) then (.v | split("/")[0]) else "" end;
  def sync: ["create", "delete", "get", "list", "patch", "update", "watch"];
  ($objects | group_by(.p) | map({key: .[0].p, value: {
    kinds: ([.[] | "\(group)/\(.k | plural)"] | unique),
    named: ([.[] | select(.k == "ClusterRole" or .k == "Role") | "escalate \(.k | plural) \(.n)"] +
      [.[] | select(.k == "ClusterRoleBinding" or .k == "RoleBinding") | "bind \(.rk | plural) \(.rn)"] | unique)}}) | from_entries) as $want |
  ($roles | map({key: (.metadata.name | sub("^argocd-sync-"; "")), value: (.rules // [])}) | from_entries) as $got |
  ([$want, $got] | map(keys) | add | unique)[] as $p |
  ($got[$p] // []) as $rules | ($want[$p] // {kinds: [], named: []}) as $w |
  (if $p == "platform" then ["bind clusterroles *", "bind roles *", "escalate clusterroles *", "escalate roles *"] else $w.named end) as $wnamed |
  ([$rules[] | select((.verbs | sort) == sync) | .apiGroups[] as $g | .resources[] | "\($g)/\(.)"] | unique) as $kinds |
  ([$rules[] | select((.verbs | length) > 0 and ((.verbs - ["bind", "escalate"]) == [])) |
    .verbs[] as $v | .resources[] as $r | (.resourceNames // ["*"])[] | "\($v) \($r) \(.)"] | unique) as $named |
  [$rules[] | select((([.apiGroups[]?, .resources[]?, .verbs[]?, .resourceNames[]?] | index("*")) != null) or has("nonResourceURLs"))] as $wild |
  [$rules[] | select(((.verbs | sort) != sync) and (((.verbs | length) == 0) or ((.verbs - ["bind", "escalate"]) != [])))] as $odd |
  [$rules[] | select((.verbs | sort) == sync and has("resourceNames"))] as $limited |
  (if ($got | has($p)) | not then "FAIL: project \($p): its renders hold objects, but argocd-sync-\($p) has no role" else empty end),
  (if ($want | has($p)) | not then "FAIL: argocd-sync-\($p): a role, but no render of project \($p)" else empty end),
  (if ($wild | length) > 0 then "FAIL: argocd-sync-\($p): a wildcard or URL: \($wild | tojson)" else empty end),
  (if ($odd | length) > 0 then "FAIL: argocd-sync-\($p): verbs neither the sync set nor bind and escalate: \($odd | tojson)" else empty end),
  (if ($limited | length) > 0 then "FAIL: argocd-sync-\($p): the sync verbs limited to names: \($limited | tojson)" else empty end),
  (if $kinds != $w.kinds then "FAIL: argocd-sync-\($p): the kinds it syncs (- in the renders only, + in the role only): \(
    (($w.kinds - $kinds) | map("-" + .)) + (($kinds - $w.kinds) | map("+" + .)) | join(" "))" else empty end),
  (if $named != $wnamed then "FAIL: argocd-sync-\($p): bind and escalate (- wanted only, + in the role only): \(
    (($wnamed - $named) | map("-" + .)) + (($named - $wnamed) | map("+" + .)) | join(" "))" else empty end)
' >"$tmp/rules.out"
if [ -s "$tmp/rules.out" ]; then
  cat "$tmp/rules.out"
  fail=1
fi

if [ "$fail" = 0 ]; then
  echo "sync accounts: ${#projects[@]} projects, each its own account with exactly its renders' kinds"
fi
exit "$fail"

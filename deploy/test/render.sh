#!/usr/bin/env bash
# Tests for deploy/charts/service, every service's values in deploy/apps, and every environment's in
# deploy/envs (make deploy; in CI, the deploy check). ADR 0045.
#   Part 1: helm lint; every service renders, alone and in each environment, and passes kubeconform;
#           each environment's image-tags.yaml holds an image tag and nothing else; the add-ons; Argo CD's
#           own chart and manifests (deploy/argocd), against its CRDs' schemas, with their delete guards.
#   Part 2: what every rendered workload has (CLAUDE.md rule 7 and Conventions), and the one ALB.
#   Part 3: each service's shutdown timing, against its README.
#   Part 4: the values schema refuses what the golden path doesn't allow.
#   Part 5: the chart's unit tests (helm-unittest), ct lint, and kube-linter on every render (ADR 0057).
#   Along the way: the add-ons (KEDA's CRDs and kube-system), and the alerts with Alertmanager (deploy/test/alerts.sh).
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
chart="$root/deploy/charts/service"
apps="$root/deploy/apps"
envs="$root/deploy/envs"
projects="$root/deploy/argocd/apps/projects.yaml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}

# assert <name> <command...>: passes when the command succeeds
assert() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then pass=$((pass + 1)); else bad "$name"; fi
}

# assert_shown <name> <command...>: like assert, and on a failure shows the end of what the command said
assert_shown() {
  local name=$1 out
  shift
  if out="$("$@" 2>&1)"; then pass=$((pass + 1)); else bad "$name"; tail -n 40 <<<"$out" | sed 's/^/    /' >&2; fi
}

for tool in helm kubeconform yq jq ct kube-linter untt promtool amtool; do
  command -v "$tool" >/dev/null || { echo "render.sh: needs $tool (mise install)" >&2; exit 2; }
done

# The Kubernetes version every render and every schema check takes: prod's EKS version (infra/live/prod/eks), as
# its minor plus ".0" (the API is the same across a minor's patch releases), so a manifest that only a newer API
# server would accept fails here, not at sync (#72). kind runs the same minor (deploy/kind/cluster.yaml, checked in
# Part 1).
kube_minor="$(sed -n 's/^[[:space:]]*kubernetes_version[[:space:]]*=[[:space:]]*"\(1[.][0-9][0-9]*\)".*/\1/p' "$root/infra/live/prod/eks/terragrunt.hcl")"
[[ $kube_minor =~ ^1[.][0-9]+$ ]] || { echo "render.sh: no kubernetes_version in infra/live/prod/eks/terragrunt.hcl" >&2; exit 2; }
kube_version="$kube_minor.0"
# kconform <kubeconform args...>: kubeconform with that version's schemas, not the newest published ones
kconform() { kubeconform -kubernetes-version "$kube_version" "$@"; }

# What a render needs and the service's values don't hold: our images' registry (the cluster's own setting, ADR 0070),
# and, for deploy/apps alone, an image tag (an environment's image-tags.yaml holds the real one).
our_registry=ghcr.io/levtovhaim
zeros="$(printf '0%.0s' $(seq 64))"
fake_tag="main-0000000@sha256:$zeros"
fake_pr_tag="pr-1-0000000@sha256:$zeros"
# Ingress annotations that send a path somewhere else or rewrite it on the way (#56): an ALB action, condition or
# transform, a Traefik middleware. Dots as [.], so the pattern reads the same inside jq's and yq's strings.
path_rewrites='^alb[.]ingress[.]kubernetes[.]io/(actions|conditions|transforms)[.]|^traefik[.]ingress[.]kubernetes[.]io/router[.]middlewares$'

ours() { [ -z "$(yq '.image.registry // ""' "$apps/$1/values.yaml")" ]; }
# image_of <service>: which of our images it runs, from its image.repository (rarebit/<image>), as ci/services.sh
# reads it: validator-migrate runs the validator's, the canary the bots' (ADR 0140)
image_of() { local repo; repo="$(yq '.image.repository' "$apps/$1/values.yaml")"; printf '%s' "${repo#rarebit/}"; }
# has_prometheus <env>: the environment runs kube-prometheus-stack (an add-on file of that chart)
has_prometheus() { grep -lqx 'addon: kube-prometheus-stack' "$envs/$1"/platform/*.yaml 2>/dev/null; }
# has_keda <env>: the environment runs KEDA (an add-on file of that chart)
has_keda() { grep -lqx '  name: keda' "$envs/$1"/platform/*.yaml 2>/dev/null; }

# render <service> <environment or "-"> [helm args...]: the manifests on stdout
render() {
  local svc=$1 env=$2 sets=() f
  local files=(-f "$apps/$svc/values.yaml")
  shift 2
  if [ "$env" = - ]; then
    ours "$svc" && sets+=(--set-string "image.tag=$fake_tag")
  else
    for f in values.yaml image-tags.yaml; do
      [ -f "$envs/$env/$svc/$f" ] && files+=(-f "$envs/$env/$svc/$f")
    done
    # A preview runs its pull request's own images, as the previews ApplicationSet passes them
    # (deploy/argocd/apps/previews.yaml, ADR 0082).
    if [ "$env" = preview ] && ours "$svc"; then
      sets+=(--set-string "image.tag=$fake_pr_tag")
    # Not pushed yet (deploy/push-images.sh writes it): render with the placeholder. A real install
    # without it fails the schema, since image.tag is required.
    elif ours "$svc" && [ ! -f "$envs/$env/$svc/image-tags.yaml" ]; then
      sets+=(--set-string "image.tag=$fake_tag")
    fi
    # Where the environment runs the Prometheus Operator, its cluster serves ServiceMonitors, as Argo CD
    # tells Helm there.
    has_prometheus "$env" && sets+=(--api-versions monitoring.coreos.com/v1/ServiceMonitor)
    # And where it runs KEDA, ScaledObjects (ADR 0101), unless before_keda is set: the same cluster while KEDA's
    # CRDs aren't in yet (ADR 0107)
    has_keda "$env" && [ -z "${before_keda:-}" ] && sets+=(--api-versions keda.sh/v1alpha1/ScaledObject)
  fi
  # Our images' registry, as the services ApplicationSet passes it (global.registry, ADR 0070)
  ours "$svc" && sets+=(--set "global.registry=$our_registry")
  # The cluster's Kubernetes version (kube_version, above), for templates that check it
  helm template "$svc" "$chart" --kube-version "$kube_version" "${files[@]}" "${sets[@]}" "$@"
}

# render_folder <env> <add-on file>: a folder add-on's manifests, as Argo CD applies them. A folder with a
# Chart.yaml is a chart; outside kind, the cluster's bootstrap writes its values (infra/modules/gitops), so it
# renders with a sample of them, deploy/test/values-<add-on>.yaml, where that exists.
render_folder() {
  local env=$1 dir args=()
  dir="$root/$(yq '.manifests' "$2")"
  if [ -f "$dir/Chart.yaml" ]; then
    local sample
    sample="$here/values-$(yq '.addon' "$2")"
    if [ -f "$sample-$env.yaml" ]; then args+=(-f "$sample-$env.yaml"); elif [ "$env" != kind ] && [ -f "$sample.yaml" ]; then args+=(-f "$sample.yaml"); fi
    helm template "$(yq '.addon' "$2")" "$dir" --kube-version "$kube_version" -n "$(yq '.namespace' "$2")" "${args[@]}"
  else
    local m
    for m in "$dir"/*.yaml; do printf -- '---\n'; cat "$m"; done
  fi
}

# chart_values <add-on file>: the values files of a chart add-on, one per line, as the platform ApplicationSet passes
# them: the add-on's own, then what its environment sets on top, where its file names one (envValues, ADR 0187)
chart_values() {
  local addon more
  addon="$(yq '.addon' "$1")" more="$(yq '.envValues // ""' "$1")"
  echo "$root/deploy/platform/$addon/values.yaml"
  [ -z "$more" ] || echo "$root/deploy/platform/$addon/values-$more.yaml"
}
# application_patch <env> <add-on file>: what the platform ApplicationSet's templatePatch makes of that file, on a
# cluster with a branch and an environment. Helm fills it in: the same Go templates and functions as Argo CD's.
application_patch() {
  local dir="$tmp/patch-chart"
  mkdir -p "$dir/templates"
  printf 'apiVersion: v2\nname: patch\nversion: 0.0.0\n' >"$dir/Chart.yaml"
  yq '.spec.templatePatch' "$root/deploy/argocd/apps/platform.yaml" >"$dir/patch.tpl"
  echo '{{ tpl (.Files.Get "patch.tpl") .Values.params }}' >"$dir/templates/patch.yaml"
  ENVIRONMENT="$1" yq '{"params": (. + {"name": "in-cluster", "server": "https://kubernetes.default.svc", "metadata":
    {"labels": {"rarebit/env": strenv(ENVIRONMENT)}, "annotations": {"rarebit/revision": "main"}}})}' "$2" >"$dir/values.yaml"
  helm template patch "$dir"
}

# The catalog entry a service's labels come from: validator-migrate is the validator's.
catalog_of() { printf '%s/catalog/%s.yaml' "$root" "${1%-migrate}"; }

name_ok() { [[ $1 =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; }

mapfile -t services < <(find "$apps" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
[ "${#services[@]}" -gt 0 ] || { echo "render.sh: no services in deploy/apps" >&2; exit 2; }
for svc in "${services[@]}"; do
  name_ok "$svc" || { echo "render.sh: deploy/apps/$svc isn't a release name" >&2; exit 2; }
done
mapfile -t environments < <([ -d "$envs" ] && find "$envs" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)

# The folder the Redis image's entrypoint loads modules from: every .so in it, none when it's empty (#72).
redis_modules=/usr/local/lib/redis/modules
# no_redis_modules <container>: a yq expression, on a pod spec, that is true when that container mounts an
# emptyDir, read-only, over that folder
no_redis_modules() {
  # shellcheck disable=SC2016 # yq's own $v, not a shell expansion
  printf '(%s | .volumeMounts[] | select(.mountPath == "%s" and .readOnly == true) | .name) as $v | [.volumes[] | select(.name == $v and has("emptyDir"))] | length == 1' "$1" "$redis_modules"
}

# --- Part 1: lint, render, schemas, image tags --------------------------------------------------------
# kind runs the minor prod runs, so what passes here against prod's version is what kind's API server takes too
mapfile -t kind_minors < <(grep -oE 'kindest/node:v1[.][0-9]+' "$root/deploy/kind/cluster.yaml" | sed 's/.*:v//' | sort -u)
assert "deploy/kind/cluster.yaml: every node runs Kubernetes $kube_minor, prod's version (found: ${kind_minors[*]:-none})" \
  test "${kind_minors[*]:-}" = "$kube_minor"
# The schemas are the cluster's: a Pod with a container field that Kubernetes added after 1.37 (hostCgroupNamespace,
# in the newest published schemas) is refused. When prod moves to a version that has it, pick a newer field again
# (diff that version's pod-v1.json with master's in yannh/kubernetes-json-schema).
cat >"$tmp/newer-field.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: newer-field
spec:
  containers:
    - name: app
      image: example.invalid/app@sha256:0000000000000000000000000000000000000000000000000000000000000000
      hostCgroupNamespace: false
EOF
# refuses_newer_field: kconform, as every check here runs it, refuses that Pod, and for that field
refuses_newer_field() {
  local out
  out="$(kconform -strict -summary -cache "${KUBECONFORM_CACHE:-$tmp}" "$tmp/newer-field.yaml" 2>&1)" && return 1
  grep -q hostCgroupNamespace <<<"$out"
}
assert "kubeconform checks against Kubernetes $kube_version: it refuses a field only a newer version has" refuses_newer_field

assert "helm lint --strict (with the game's values)" \
  helm lint --strict "$chart" -f "$apps/game/values.yaml" --set "global.registry=$our_registry" --set-string "image.tag=$fake_tag"

# Every render: "-/<service>" for deploy/apps alone, "<env>/<service>" for an environment's stack.
renders=()
check_render() {
  local env=$1 svc=$2 id="$1/$2" out="$tmp/${1}_${2}.yaml"
  if render "$svc" "$env" >"$out" 2>"$out.err"; then
    pass=$((pass + 1))
    renders+=("$id")
    assert "$id passes kubeconform" kconform -strict -summary -cache "${KUBECONFORM_CACHE:-$tmp}" -schema-location default -schema-location "$here/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$out"
  else
    bad "$id renders: $(grep -m1 -v '^$' "$out.err")"
  fi
}
for svc in "${services[@]}"; do check_render - "$svc"; done

for env in "${environments[@]}"; do
  name_ok "$env" || { bad "deploy/envs/$env isn't a valid environment name"; continue; }
  # An environment's folders name services in deploy/apps; it deploys every service there, with its
  # own layers where it has them (docs/runbooks/eks.md).
  while IFS= read -r d; do
    [ "$d" = platform ] && continue
    [ -d "$apps/$d" ] || bad "deploy/envs/$env/$d isn't a service in deploy/apps"
    # Argo CD skips a layer it can't find (ignoreMissingValueFiles), so a misnamed one would vanish quietly.
    while IFS= read -r file; do
      [[ $file == values.yaml || $file == image-tags.yaml ]] ||
        bad "deploy/envs/$env/$d/$file: a service's layers are values.yaml and image-tags.yaml only"
    done < <(find "$envs/$env/$d" -mindepth 1 -printf '%f\n')
  done < <(find "$envs/$env" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort)
  # Its add-ons (deploy/argocd/apps/platform.yaml), files with no code-owner exception (.github/CODEOWNERS).
  # The platform ApplicationSet pastes their values into an Application, so each is held to a strict form:
  # names and namespaces as Kubernetes writes them, a project that allows that namespace, and either a
  # chart from one of that project's repositories, exactly pinned, with values in deploy/platform/<addon>/,
  # or a folder of manifests in deploy/platform/.
  assert "$env/platform: add-on files only, no folders" \
    test -z "$([ -d "$envs/$env/platform" ] && find "$envs/$env/platform" -mindepth 1 -type d)"
  for f in "$envs/$env"/platform/*.yaml; do
    [ -e "$f" ] || continue
    id="$env/platform/$(basename "$f")"
    addon="$(yq '.addon' "$f")"
    project="$(yq '.appProject' "$f")"
    assert "$id: names its add-on, namespace, project and whether to create the namespace" \
      yq -e 'has("addon") and has("namespace") and has("appProject") and (.createNamespace | tag == "!!bool")' "$f"
    # The matrix merges these keys with the cluster generator's own (name, server, project, metadata...),
    # and the cluster's win: a file's "project" was replaced by the cluster's empty one. Only these keys.
    assert "$id: only the keys the platform ApplicationSet reads" \
      yq -e '(keys - ["addon", "namespace", "appProject", "createNamespace", "chart", "manifests", "ignoreDifferences", "envValues"]) | length == 0' "$f"
    # Fields Argo CD neither compares nor changes (ADR 0124): each entry names one object, by kind and name, never
    # a whole kind, and the fields as JSON pointers or jq paths. Nothing else, so drift can't hide behind it.
    if [ "$(yq 'has("ignoreDifferences")' "$f")" = true ]; then
      assert "$id: ignoreDifferences names one object per entry, by kind and name, and its fields" \
        yq -e '(.ignoreDifferences | tag == "!!seq" and length > 0) and ([.ignoreDifferences[] | select(tag != "!!map"
          or ((keys - ["group", "kind", "name", "jsonPointers", "jqPathExpressions"]) | length > 0)
          or ((.kind // "") | test("^[A-Z][A-Za-z]+$") | not) or ((.name // "") | test("^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$") | not)
          or (((.jsonPointers // []) + (.jqPathExpressions // [])) | length == 0))] | length == 0)' "$f"
      assert "$id: the platform ApplicationSet keeps those fields on sync too (RespectIgnoreDifferences)" \
        yq -e '.spec.template.spec.syncPolicy.syncOptions | contains(["RespectIgnoreDifferences=true"])' "$root/deploy/argocd/apps/platform.yaml"
    fi
    assert "$id: the add-on is named after its file" test "$addon.yaml" = "$(basename "$f")"
    assert "$id: the add-on and namespace are Kubernetes names" \
      yq -e '(.addon | test("^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$")) and (.namespace | test("^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"))' "$f"
    assert "$id: no service has the add-on's name" test ! -d "$apps/$addon"
    assert "$id: project $project is platform, karpenter, keda, logging, traefik, rarebit-platform, policies or teardown" bash -c "[[ '$project' =~ ^(platform|karpenter|keda|logging|traefik|rarebit-platform|policies|teardown)\$ ]]"
    assert "$id: project $project allows namespace $(yq '.namespace' "$f")" bash -c \
      "yq 'select(.metadata.name == \"$project\") | .spec.destinations[].namespace' '$projects' | grep -qx \"\$(yq '.namespace' '$f')\""
    assert "$id: a chart or a folder of manifests, not both" \
      yq -e '(has("chart") and (has("manifests") | not)) or (has("manifests") and (has("chart") | not))' "$f"
    if [ "$(yq 'has("chart")' "$f")" = true ]; then
      assert "$id: the chart's repository is one of project $project's" bash -c \
        "yq 'select(.metadata.name == \"$project\") | .spec.sourceRepos[]' '$projects' | grep -qxF \"\$(yq '.chart.repoURL' '$f')\""
      assert "$id: the chart's name is a chart name" yq -e '.chart.name | test("^[a-z0-9][a-z0-9-]*$")' "$f"
      assert "$id: the chart's version is exact" bash -c "[[ \"\$(yq '.chart.version' '$f')\" =~ ^[0-9]+\.[0-9]+\.[0-9]+\$ ]]"
      assert "$id: its values are in deploy/platform/$addon/values.yaml" test -f "$root/deploy/platform/$addon/values.yaml"
      if [ "$(yq 'has("envValues")' "$f")" = true ]; then
        # An environment takes its own file only, so a change to one environment's never reaches another
        assert "$id: envValues is its own environment, with its values in deploy/platform/$addon/values-$env.yaml (ADR 0187)" \
          bash -c "[ \"\$(yq '.envValues' '$f')\" = '$env' ] && [ -f '$root/deploy/platform/$addon/values-$env.yaml' ]"
      fi
      # The renders below take chart_values' files: they're the ones the ApplicationSet passes, in the same order
      want="$(chart_values "$f" | sed "s|^$root/|\$values/|" | paste -sd, -)"
      got="$(application_patch "$env" "$f" 2>/dev/null | yq '.spec.sources[0].helm.valueFiles | join(",")')"
      assert "$id: the platform ApplicationSet passes its values files ($want; it passes: ${got:-none})" test -n "$got" -a "$got" = "$want"
    else
      assert "$id: its manifests are a folder in deploy/platform/" bash -c \
        "m=\"\$(yq '.manifests' '$f')\"; [[ \$m =~ ^(deploy/platform/[a-z0-9-]+|platform/policies)\$ ]] && [ -d '$root'/\"\$m\" ]"
      # Valid against their schemas, the custom ones in deploy/test/schemas. CloudNativePG's Cluster and
      # External Secrets' ClusterSecretStore are skipped: their schemas are 420 and 455 KB (the second lists
      # every secret provider). A folder that is a chart (deploy/platform/postgres) is
      # rendered first, as Argo CD renders it, with the values a bootstrap writes for it (render_folder).
      out="$tmp/folder_${env}_$addon.yaml"
      if render_folder "$env" "$f" >"$out" 2>"$out.err"; then
        assert "$id: its manifests pass kubeconform" kconform -strict -summary -cache "${KUBECONFORM_CACHE:-$tmp}" \
          -schema-location default -schema-location "$here/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
          -skip postgresql.cnpg.io/v1/Cluster,external-secrets.io/v1/ClusterSecretStore "$out"
      else
        bad "$id renders: $(grep -m1 -v '^$' "$out.err")"
      fi
    fi
  done
  for svc in "${services[@]}"; do
    tags="$envs/$env/$svc/image-tags.yaml"
    if ours "$svc" && [ "$env" = kind ]; then
      # kind runs images built from the checkout, which its bootstrap passes to Argo CD (ADR 0052): a
      # digest from one machine means nothing on another.
      assert "kind/$svc: no image-tags.yaml (kind's images come from its bootstrap)" test ! -e "$tags"
    elif [ "$env" = preview ]; then
      # A preview's images are its pull request's, from CI's state file (ADR 0082), never a pin in git.
      assert "preview/$svc: no image-tags.yaml (a preview's images are its pull request's)" test ! -e "$tags"
    elif ours "$svc"; then
      # A promotion changes only this file (CLAUDE.md → Conventions), and it has no code owner: it may
      # hold an image tag and nothing else. Its text is matched, not parsed: yq drops a merge key Helm applies.
      if [ -e "$tags" ] || [ -L "$tags" ]; then
        assert "$env/$svc: image-tags.yaml holds image.tag and nothing else, a main build by digest" \
          bash "$root/ci/promotion-guard.sh" --file "$tags"
      else
        echo "note: $env/$svc has no image-tags.yaml yet (deploy/push-images.sh writes it); rendered with a placeholder tag" >&2
      fi
    else
      assert "$env/$svc: an upstream image has no image-tags.yaml" test ! -e "$tags"
    fi
    check_render "$env" "$svc"
  done
  # The migrate Job runs the serving binary's migrations: the two always share one image.
  if [ -f "$envs/$env/validator/image-tags.yaml" ] || [ -f "$envs/$env/validator-migrate/image-tags.yaml" ]; then
    assert "$env: validator and validator-migrate run the same image" \
      test "$(yq '.image.tag' "$envs/$env/validator/image-tags.yaml" 2>/dev/null)" = "$(yq '.image.tag' "$envs/$env/validator-migrate/image-tags.yaml" 2>/dev/null)"
  fi
done

# The promotion lane has no code owner (.github/CODEOWNERS), so its file name may appear in one place
# only: deploy/envs/<env>/<service>/image-tags.yaml, for a service in deploy/apps.
while IFS= read -r f; do
  rel="${f#"$envs"/}"
  svc="$(cut -d/ -f2 <<<"$rel")"
  if [[ $rel =~ ^[a-z0-9-]+/[a-z0-9-]+/image-tags\.yaml$ ]] && [ "$svc" != platform ] && [ -d "$apps/$svc" ]; then
    pass=$((pass + 1))
  else
    bad "deploy/envs/$rel: an image-tags.yaml outside deploy/envs/<env>/<service>/"
  fi
done < <(find "$envs" -name image-tags.yaml | sort)
# kind's registry is for kind only.
assert "localhost:5001 appears only under deploy/envs/kind" \
  test -z "$(grep -rlF 'localhost:5001' "$apps" "$envs" | grep -v "^$envs/kind/")"
# What holds state is never deleted by Argo CD (ADR 0051): not by a prune, not with its Application. The
# Postgres cluster as each environment renders it (render_folder).
guarded() { # guarded <manifests file> <kind>: every object of the kind carries Delete=false and Prune=false
  yq ea -e "[select(.kind == \"$2\") | .metadata.annotations[\"argocd.argoproj.io/sync-options\"] // \"\" | split(\",\") |
    (contains([\"Delete=false\"]) and contains([\"Prune=false\"]))] | [length > 0, all] | all" "$1"
}
assert "deploy/platform/namespace/namespace.yaml: Argo CD never deletes it (Delete=false, Prune=false)" \
  guarded "$root/deploy/platform/namespace/namespace.yaml" Namespace
postgres_renders=0
for out in "$tmp"/folder_*_postgres.yaml; do
  [ -e "$out" ] || continue
  postgres_renders=$((postgres_renders + 1))
  id="$(basename "$out" .yaml)"
  assert "${id#folder_}: Argo CD never deletes the Postgres cluster (Delete=false, Prune=false)" guarded "$out" Cluster
done
assert "the Postgres cluster's delete guard was checked in each environment ($postgres_renders)" test "$postgres_renders" -ge 2
# Outside kind, the Postgres cluster backs up to and restores from S3 with the bootstrap's values (ADR 0073):
# its own generation, never the one it restores from.
for env in "${environments[@]}"; do
  out="$tmp/folder_${env}_postgres.yaml"
  [ "$env" != kind ] && [ -e "$out" ] || continue
  assert "$env/postgres: backs up to its own generation, restores from the previous one, takes a base backup at once" \
    yq ea -e '[select(.kind == "Cluster") | ((.spec.backup.barmanObjectStore.serverName != .spec.externalClusters[0].barmanObjectStore.serverName)
      and (.spec.bootstrap.recovery.source == .spec.externalClusters[0].name))] + [select(.kind == "ScheduledBackup") | .spec.immediate] | [length == 2, all] | all' "$out"
  # How it logs in to its storage: in prod with the pod's own AWS role, and it removes its old backups; on the server
  # with a key from a Secret, at the storage's own address, and it removes nothing (that key can't, ADR 0188)
  want='["the pod role","the pod role","7d",0]'
  [ "$env" != ovh ] || want='["key at https://s3.example.test.com","key at https://s3.example.test.com",null,2]'
  assert "$env/postgres: it reads and writes its backups as this environment does" test "$(yq ea -o=json -I=0 'select(.kind == "Cluster") | .spec' "$out" | jq -c '
    def login: if .s3Credentials == {inheritFromIAMRole: true} and .endpointURL == null then "the pod role"
      elif .s3Credentials == ({accessKeyId: "access-key-id", secretAccessKey: "secret-access-key", region: "region"} | map_values({name: "backup-storage", key: .}))
      then "key at \(.endpointURL)" else "neither: \(.)" end;
    [(.backup.barmanObjectStore | login), (.externalClusters[0].barmanObjectStore | login), .backup.retentionPolicy,
      ([.env[]? | select(.name == ("AWS_REQUEST_CHECKSUM_CALCULATION", "AWS_RESPONSE_CHECKSUM_VALIDATION") and .value == "when_required")] | length)]')" = "$want"
done
# The roles the services log in as, in each environment's Postgres and in a preview's: the validator's, which only
# reads (ADR 0155), and ingest's, which only adds answers (ADR 0177). CloudNativePG's two managed roles, each a plain
# login with no other attribute, its password in the Secret rarebit-pg-<role>. Each Secret is random at each render,
# so Argo CD must keep the first one (ignoreDifferences on its /data).
login_roles=(validator ingest)
managed_roles() { # managed_roles <id> <manifests file>
  assert "$1: two managed roles, validator and ingest: plain logins whose passwords are in rarebit-pg-<role>, ingest at most 12 connections" \
    test "$(yq ea -N -o=json -I=0 'select(.kind == "Cluster") | .spec.managed.roles | map(del(.comment))' "$2")" = \
    '[{"name":"validator","ensure":"present","login":true,"passwordSecret":{"name":"rarebit-pg-validator"}},{"name":"ingest","ensure":"present","login":true,"connectionLimit":12,"passwordSecret":{"name":"rarebit-pg-ingest"}}]'
}
role_login() { # role_login <id> <manifests file> <namespace> <role>
  local sel="select(.kind == \"Secret\" and .metadata.name == \"rarebit-pg-$4\")" user pw uri
  assert "$1: one Secret rarebit-pg-$4, basic-auth, watched by CloudNativePG (cnpg.io/reload)" \
    test "$(yq ea -N "[$sel] | length" "$2"),$(yq ea -N "$sel | .type" "$2"),$(yq ea -N "$sel | .metadata.labels[\"cnpg.io/reload\"]" "$2")" = \
    "1,kubernetes.io/basic-auth,true"
  user="$(yq ea -N "$sel | .data.username | @base64d" "$2")"
  pw="$(yq ea -N "$sel | .data.password | @base64d" "$2")"
  uri="$(yq ea -N "$sel | .data.uri | @base64d" "$2")"
  # The values are a render's own random ones, never a cluster's: a failure shows none of them.
  # shellcheck disable=SC2016 # the inner bash's own $1 to $5, not this shell's
  assert "$1: its login is $4, a random password, and the URL to the database app on rarebit-pg-rw.$3" \
    bash -c '[ "$1" = "$5" ] && [[ $2 =~ ^[A-Za-z0-9]{48}$ ]] && [ "$3" = "postgresql://$5:$2@rarebit-pg-rw.$4:5432/app" ]' \
    _ "$user" "$pw" "$uri" "$3" "$4"
}
role_kept() { # role_kept <id> <file> <yq path to the ignoreDifferences list> <role>
  assert "$1: Argo CD keeps the first rarebit-pg-$4 (ignoreDifferences on its /data)" \
    yq ea -e "[$3[] | select(.kind == \"Secret\" and .name == \"rarebit-pg-$4\" and ((.jsonPointers | join(\",\")) == \"/data\"))] | length == 1" "$2"
}
role_envs=0
for env in "${environments[@]}"; do
  out="$tmp/folder_${env}_postgres.yaml"
  [ -e "$out" ] || continue
  role_envs=$((role_envs + 1))
  managed_roles "$env/postgres" "$out"
  for role in "${login_roles[@]}"; do
    role_login "$env/postgres" "$out" rarebit "$role"
    role_kept "$env/platform/postgres.yaml" "$envs/$env/platform/postgres.yaml" '.ignoreDifferences' "$role"
  done
done
assert "the services' roles were checked in each environment's Postgres ($role_envs)" test "$role_envs" -ge 2
# A ServiceMonitor's kind comes from the Prometheus Operator's CRDs (ADR 0053): only an environment that runs
# kube-prometheus-stack has one. The chart renders one only where the cluster serves the kind, so elsewhere
# the check renders as if it did: what it tests is that no other environment's values ask for one.
# Where it runs, each of our services that serves (a Deployment of one of our images, ci/services.sh) has one.
served="$(bash "$root/ci/services.sh" deployed | while read -r svc _; do
  [ "$(yq '.mode // "deployment"' "$apps/$svc/values.yaml")" = deployment ] && echo "$svc"
done | sort | paste -sd, -)"
for env in "${environments[@]}"; do
  if has_prometheus "$env"; then
    monitors="$(cat "$tmp/${env}"_*.yaml 2>/dev/null | yq ea -N '[select(.kind == "ServiceMonitor") | .metadata.name] | sort | join(",")')"
    assert "$env: each of our services that serves (${served:-none}) has a ServiceMonitor${monitors:+ (have: $monitors)}" \
      test -n "$served" -a "$monitors" = "$served"
  else
    monitors="$(for svc in "${services[@]}"; do render "$svc" "$env" --api-versions monitoring.coreos.com/v1/ServiceMonitor 2>/dev/null; done |
      yq ea -N '[select(.kind == "ServiceMonitor") | .metadata.name] | sort | join(",")')"
    assert "$env: no service asks for a ServiceMonitor (no Prometheus there)${monitors:+ (do: $monitors)}" test -z "$monitors"
  fi
done

# What an up waits for (ci/services.sh add-on-kinds, deploy/wait-add-on-kinds.sh, ADR 0183) is what the chart renders
# there: one missing from that list would go missing from the cluster unseen.
for env in "${environments[@]}"; do
  has_prometheus "$env" || has_keda "$env" || continue
  rendered="$(cat "$tmp/${env}"_*.yaml 2>/dev/null | yq ea -N '[(select(.kind == "ServiceMonitor") | .metadata.name + " servicemonitors.monitoring.coreos.com"),
    (select(.kind == "ScaledObject") | .metadata.name + " scaledobjects.keda.sh")] | .[]' | sort)"
  listed_kinds="$(bash "$root/ci/services.sh" add-on-kinds "$env")"
  assert "$env: an up waits for each ServiceMonitor and ScaledObject the chart renders there ($(grep -c . <<<"$rendered"))" \
    test -n "$rendered" -a "$listed_kinds" = "$rendered"
done

# A ScaledObject's kind comes from KEDA's CRDs (ADR 0101), the same way: only an environment that runs KEDA has
# one, and there the Deployment it scales has no replicas of its own, so Argo CD never resets what KEDA set.
for env in "${environments[@]}"; do
  if has_keda "$env"; then
    scaled="$(cat "$tmp/${env}"_*.yaml 2>/dev/null | yq ea -N '[select(.kind == "ScaledObject") | .metadata.name] | sort | join(",")')"
    assert "$env: the game has a ScaledObject (${scaled:-none})" test "$scaled" = game
    websockets=""
    for svc in "${services[@]}"; do
      f="$tmp/${env}_${svc}.yaml"
      [ -f "$f" ] && [ "$(yq ea -N '[select(.kind == "Deployment")] | length' "$f")" = 1 ] || continue
      if [ "$(yq ea -N '[select(.kind == "ScaledObject")] | length' "$f")" = 1 ]; then
        # yq binds "and" looser than "|": everything after the select goes in parentheses.
        assert "$env/$svc: KEDA scales it, so its Deployment has no replicas" \
          test "$(yq ea -N 'select(.kind == "Deployment") | (.spec | has("replicas"))' "$f")" = false
        assert "$env/$svc: its ScaledObject scales its own Deployment, never below 1, on Prometheus, holding replicas when it can't read it" \
          test "$(yq ea -N "select(.kind == \"ScaledObject\") | ((.spec.scaleTargetRef.name == \"$svc\") and (.spec.minReplicaCount >= 1) and (.spec.maxReplicaCount >= .spec.minReplicaCount)
            and ((.spec.triggers | length) == 1) and (.spec.triggers[0].type == \"prometheus\") and (.spec.fallback.behavior == \"currentReplicasIfHigher\"))" "$f")" = true
        # The same cluster before it serves KEDA's kind (a new environment, KEDA still installing): no ScaledObject
        # yet, and the Deployment runs the ScaledObject's minimum of its own, not Kubernetes' default of one pod
        # (ADR 0107). Argo CD drops the replicas once the kind is served.
        early="$tmp/before-keda_${env}_${svc}.yaml"
        before_keda=1 render "$svc" "$env" >"$early" 2>/dev/null
        min="$(yq ea -N 'select(.kind == "ScaledObject") | .spec.minReplicaCount' "$f")"
        got="$(yq ea -N '[select(.kind == "ScaledObject")] | length' "$early") $(yq ea -N 'select(.kind == "Deployment") | .spec.replicas' "$early")"
        assert "$env/$svc: before the cluster serves KEDA's kind, no ScaledObject and the Deployment at its minimum, $min (is: ${got:-nothing rendered})" \
          test "$got" = "0 $min"
        # Its players hold WebSockets (an Ingress for /socket.io, ADR 0020): a rollout starts every new pod at once, so a
        # player drained from an old pod lands on a new one, never on an old pod that drains next. A count would cover
        # only some of the pods KEDA started (ADR 0106).
        if [ "$(yq ea -N '[select(.kind == "Ingress") | .spec.rules[].http.paths[].path] | any_c(. == "/socket.io")' "$f")" = true ]; then
          websockets+="$svc "
          assert "$env/$svc: autoscaled with WebSockets, so a rollout starts every new pod at once (maxSurge 100%) and stops none first" \
            test "$(yq ea -N 'select(.kind == "Deployment") | .spec.strategy.rollingUpdate.maxSurge + " " + (.spec.strategy.rollingUpdate.maxUnavailable | tostring)' "$f")" = "100% 0"
        fi
      else
        assert "$env/$svc: no ScaledObject, so its Deployment has its replicas" \
          test "$(yq ea -N 'select(.kind == "Deployment") | (.spec.replicas >= 1)' "$f")" = true
      fi
    done
    # The surge check above found the game: an Ingress path renamed would skip it without a word.
    assert "$env: the autoscaled WebSocket services are the game (${websockets:-none})" test "$websockets" = "game "
  else
    scaled="$(for svc in "${services[@]}"; do render "$svc" "$env" --api-versions keda.sh/v1alpha1/ScaledObject 2>/dev/null; done |
      yq ea -N '[select(.kind == "ScaledObject") | .metadata.name] | sort | join(",")')"
    assert "$env: no service asks for autoscaling (no KEDA there)${scaled:+ (do: $scaled)}" test -z "$scaled"
  fi
done

# Every add-on chart renders with its values, as Argo CD renders it (the cluster's Kubernetes version), and:
#   - every image it would run is pinned by digest (CLAUDE.md rule 4): the image fields, and an image passed
#     to a container as a flag (the Prometheus Operator's config reloader);
#   - every object it puts in a namespace lands in one its project allows (deploy/argocd/apps/projects.yaml),
#     the add-on's own by default.
# helm template fetches the chart, at its pinned version, from its repository: up to three tries, since a
# chart repository is a web page that can blink.
# A repository without a scheme is an OCI registry, as Argo CD writes it (deploy/envs/prod/platform/karpenter.yaml):
# helm template takes the chart's name after --repo, or the chart's whole oci:// reference.
helm_fetch() { # helm_fetch <out> <release> <chart> <repository> <version> <namespace> <values file>...
  local try from=("$3" --repo "$4") out=$1 release=$2 version=$5 ns=$6 f values=()
  [[ $4 == https://* ]] || from=("oci://$4/$3")
  shift 6
  for f in "$@"; do values+=(-f "$f"); done
  for try in 1 2 3; do
    helm template "$release" "${from[@]}" --version "$version" --kube-version "$kube_version" -n "$ns" "${values[@]}" >"$out" 2>"$out.err" && return 0
    [ "$try" = 3 ] || sleep $((try * 5))
  done
  return 1
}
fetch_chart() { # fetch_chart <add-on file> <out>
  local values
  mapfile -t values < <(chart_values "$1")
  helm_fetch "$2" "$(yq '.addon' "$1")" "$(yq '.chart.name' "$1")" "$(yq '.chart.repoURL' "$1")" \
    "$(yq '.chart.version' "$1")" "$(yq '.namespace' "$1")" "${values[@]}"
}
# unpinned_images <rendered file>: each image in it not pinned by digest, one per line
unpinned_images() {
  { yq ea -N '.. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' "$1"
    grep -oE -- '--[a-z-]+=[a-z0-9.-]+\.[a-z]{2,}/[^ "]+:[^ "]+' "$1" | cut -d= -f2; } | grep -v '@sha256:[0-9a-f]\{64\}$' | sort -u
}
while IFS= read -r f; do
  [ "$(yq 'has("chart")' "$f")" = true ] || continue
  env="$(basename "$(dirname "$(dirname "$f")")")"
  addon="$(yq '.addon' "$f")"
  out="$tmp/addon_${env}_$addon.yaml"
  if fetch_chart "$f" "$out"; then
    pass=$((pass + 1))
    unpinned="$(unpinned_images "$out")"
    assert "$env/$addon: every image pinned by digest${unpinned:+ (not: $(tr '\n' ' ' <<<"$unpinned"))}" test -z "$unpinned"
    allowed="$(yq "select(.metadata.name == \"$(yq '.appProject' "$f")\") | .spec.destinations[].namespace" "$projects")"
    outside="$(yq ea -N '.metadata.namespace | select(. != null)' "$out" | sort -u | grep -vxF "$allowed")"
    assert "$env/$addon: nothing outside its project's namespaces${outside:+ (in: $(tr '\n' ' ' <<<"$outside"))}" test -z "$outside"
    # A chart that makes its certificates at render time (Helm's genCA) makes a new CA and key at every render,
    # and Argo CD renders again whenever its cache misses: a sync can then pair a webhook's caBundle from one
    # render with the Secret from another, and the API server refuses the webhook (ADR 0124). Each webhook
    # configuration that comes with a caBundle, and each Secret that comes with a TLS key, is in the add-on's
    # ignoreDifferences with those fields. Each entry there names an object the chart renders: an entry a chart
    # update left behind would ignore nothing. yq e, not ea: one document at a time (ea's + joins every name
    # with every kind).
    made="$(yq e -N 'select((.kind == "MutatingWebhookConfiguration" or .kind == "ValidatingWebhookConfiguration")
      and ([.webhooks[]?.clientConfig.caBundle // ""] | map(select(. != "")) | length > 0)) | .kind + "/" + .metadata.name' "$out"
      yq e -N 'select(.kind == "Secret" and ((.data // {}) | has("tls.key"))) | .kind + "/" + .metadata.name' "$out")"
    kept="$(yq '.ignoreDifferences[]? | select((.kind == "Secret" and ((.jsonPointers // []) | contains(["/data"])))
      or (.kind != "Secret" and ((.jqPathExpressions // []) | contains([".webhooks[]?.clientConfig.caBundle"])))) | .kind + "/" + .name' "$f")"
    loose="$(grep -vxF -f <(printf '%s\n' "$kept") <<<"$made" | grep -v '^$' || true)"
    assert "$env/$addon: what its chart generates at each render is in its ignoreDifferences${loose:+ (not: $(tr '\n' ' ' <<<"$loose"))}" test -z "$loose"
    stale="$(yq '.ignoreDifferences[]? | .kind + "/" + .name' "$f" | grep -vxF -f <(yq e -N 'select(.kind != null) | .kind + "/" + .metadata.name' "$out") || true)"
    assert "$env/$addon: each ignoreDifferences entry names an object its chart renders${stale:+ (not: $(tr '\n' ' ' <<<"$stale"))}" test -z "$stale"
  else
    bad "$env/$addon renders: $(grep -m1 -v '^$' "$out.err")"
  fi
done < <(find "$envs" -path '*/platform/*.yaml' | sort)
# An environment's values file no add-on file names would never be read, and look as if it were
for f in "$root"/deploy/platform/*/values-*.yaml; do
  [ -e "$f" ] || continue
  addon="$(basename "$(dirname "$f")")" env="$(basename "$f" .yaml)"
  env="${env#values-}"
  assert "${f#"$root"/}: deploy/envs/$env/platform/$addon.yaml takes it (envValues)" \
    test "$(yq '.envValues // ""' "$envs/$env/platform/$addon.yaml" 2>/dev/null)" = "$env"
done
# kube-prometheus-stack's CRDs come with its chart: turned off, Argo CD would prune them, and every
# ServiceMonitor, rule and the Prometheus itself with them (ADR 0053).
assert "kube-prometheus-stack keeps its CRDs (crds.enabled)" \
  test "$(yq '.crds.enabled' "$root/deploy/platform/kube-prometheus-stack/values.yaml")" = true
# CloudNativePG's CRDs come with its chart too, with helm.sh/resource-policy: keep, which Argo CD honors as
# Delete=false only, not Prune=false: were the Cluster CRD to leave the render (crds.create false, or a chart
# that moved it), Argo CD would prune it, and every Postgres cluster and its volume with it.
for env in "${environments[@]}"; do
  postgres=0 operators=0
  for f in "$envs/$env"/platform/*.yaml; do
    [ -e "$f" ] || continue
    [ "$(yq '.manifests // ""' "$f")" = deploy/platform/postgres ] && postgres=1
    [ "$(yq '.chart.name // ""' "$f")" = cloudnative-pg ] || continue
    operators=$((operators + 1))
    out="$tmp/addon_${env}_$(yq '.addon' "$f").yaml"
    assert "$env/$(yq '.addon' "$f"): CloudNativePG's chart renders the Cluster CRD (crds.create)" \
      test "$(yq ea -N 'select(.kind == "CustomResourceDefinition") | .metadata.name' "$out" 2>/dev/null | grep -cx clusters.postgresql.cnpg.io)" = 1
  done
  [ "$postgres" = 0 ] || assert "$env: its Postgres cluster's operator, CloudNativePG, is one of its add-ons" test "$operators" -ge 1
done
# Kyverno's CRDs, from its chart and its kyverno-api subchart, are never pruned: deleting one deletes every
# policy or report of its kind (ADR 0054).
for out in "$tmp"/addon_*_kyverno.yaml; do
  [ -e "$out" ] || continue
  unguarded="$(yq ea -N 'select(.kind == "CustomResourceDefinition") | select((.metadata.annotations["argocd.argoproj.io/sync-options"] // "") | test("(^|,)Prune=false(,|$)") | not) | .metadata.name' "$out")"
  assert "kyverno: every CRD it renders carries Prune=false${unguarded:+ (not: $(tr '\n' ' ' <<<"$unguarded"))}" test -z "$unguarded"
done
# A ValidatingPolicy that scans in the background reports only on kinds Kyverno's reports controller may get, list
# and watch; for any other, Kyverno marks the policy not ready (RBACPermissionsGranted false) and Argo CD shows the
# policies app Degraded, with no report at all. Its roles are the ClusterRoles bound to its account plus those its
# aggregated ClusterRole selects, as rendered; the one role the render can't show is Kubernetes' own `view`, which
# it is bound to as well and which covers pods. Every kind each background policy matches must be in them.
for out in "$tmp"/addon_*_kyverno.yaml; do
  [ -e "$out" ] || continue
  env="${out#"$tmp"/addon_}"; env="${env%_kyverno.yaml}"
  bound="$(yq e -N 'select(.kind == "ClusterRoleBinding") | select(.subjects[]?.name == "kyverno-reports-controller") | .roleRef.name' "$out" | sort -u)"
  # The aggregated ClusterRole takes in every ClusterRole whose labels hold all of one of its selectors.
  selectors="$(yq e -N 'select(.kind == "ClusterRole" and .metadata.name == "kyverno:reports-controller") | .aggregationRule.clusterRoleSelectors[] | .matchLabels | to_entries | map(.key + "=" + .value) | join(" ")' "$out")"
  labelled="$(yq e -N 'select(.kind == "ClusterRole") | .metadata.name + " " + ((.metadata.labels // {}) | to_entries | map(.key + "=" + .value) | join(" "))' "$out")"
  roles="$bound"
  while read -r -a sel_kv; do
    [ "${#sel_kv[@]}" -gt 0 ] || continue
    while read -r crole clabels; do
      all=1
      for kv in "${sel_kv[@]}"; do [[ " $clabels " == *" $kv "* ]] || { all=0; break; }; done
      [ "$all" = 0 ] || roles+=$'\n'"$crole"
    done <<<"$labelled"
  done <<<"$selectors"
  # One line per granted group/resource: "<group> <resource> <verbs>", the core group written "core".
  granted="$(
    while IFS= read -r role; do
      [ -n "$role" ] || continue
      # shellcheck disable=SC2016 # yq's own variables
      ROLE="$role" yq e -N 'select(.kind == "ClusterRole" and .metadata.name == strenv(ROLE)) | .rules[]? | .apiGroups[] as $g | .resources[] as $r | ($g | sub("^$"; "core")) + " " + $r + " " + (.verbs | join(","))' "$out"
    done < <(sort -u <<<"$roles")
  )"
  uncovered=""
  for pol in "$root"/platform/policies/*.yaml; do
    [ "$(yq '.kind' "$pol")" = ValidatingPolicy ] || continue
    [ "$(yq '.spec.evaluation.background.enabled // true' "$pol")" = true ] || continue
    # shellcheck disable=SC2016 # yq's own variables
    while read -r g r; do
      [ -n "$r" ] || continue
      if [ "$g $r" = "core pods" ] && grep -qx view <<<"$bound"; then continue; fi
      ok=0
      while read -r gg rr verbs; do
        [ "$gg" = "$g" ] || [ "$gg" = '*' ] || continue
        [ "$rr" = "$r" ] || [ "$rr" = '*' ] || continue
        if [[ ",$verbs," == *,\*,* ]] || { [[ ",$verbs," == *,get,* ]] && [[ ",$verbs," == *,list,* ]] && [[ ",$verbs," == *,watch,* ]]; }; then ok=1; break; fi
      done <<<"$granted"
      [ "$ok" = 1 ] || uncovered+="$(basename "$pol" .yaml):$g/$r "
    done < <(yq -N '.spec.matchConstraints.resourceRules[] | .apiGroups[] as $g | .resources[] as $r | ($g | sub("^$"; "core")) + " " + $r' "$pol")
  done
  assert "$env/kyverno: its reports controller may get, list and watch every kind a background policy matches${uncovered:+ (not: $uncovered)}" \
    test -n "$bound" -a -n "$granted" -a -z "$uncovered"
done
# The one ALB belongs to the app namespace (ADR 0175). An IngressGroup spans namespaces: an Ingress of class alb in
# any namespace, with the group's name, would join the ALB and could take a host or a path from the game or the web
# UI. In each environment with the AWS Load Balancer Controller, the one class of that controller is the class the
# services' Ingresses name, and it links IngressClassParams that admit only the namespace Argo CD deploys the
# services into (by kubernetes.io/metadata.name, which the API server sets to the name), and that put every Ingress of
# the class in the group the services' Ingresses name. The chart sends the class and its parameters as one List.
app_ns="$(yq '.spec.template.spec.destination.namespace' "$root/deploy/argocd/apps/services.yaml")"
lbc_envs=0
for f in "$envs"/*/platform/aws-load-balancer-controller.yaml; do
  [ -e "$f" ] || continue
  env="$(basename "$(dirname "$(dirname "$f")")")"
  lbc_envs=$((lbc_envs + 1))
  out="$tmp/addon_${env}_$(yq '.addon' "$f").yaml"
  classes="$tmp/ingressclasses_$env.yaml"
  yq e 'select(.kind == "List") | .items[] | split_doc' "$out" >"$classes" 2>/dev/null # with "---" between them
  assert "$env/aws-load-balancer-controller: its IngressClass and IngressClassParams pass kubeconform" \
    kconform -strict -summary -cache "${KUBECONFORM_CACHE:-$tmp}" -schema-location default \
    -schema-location "$here/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" "$classes"
  # The class and group the environment's Ingresses name: one each, or the checks below would compare nothing.
  ingresses="$(for id in "${renders[@]}"; do
    [ "${id%%/*}" = "$env" ] || continue
    yq ea -o=json -I0 'select(.kind == "Ingress") | {"class": .spec.ingressClassName, "group": .metadata.annotations["alb.ingress.kubernetes.io/group.name"]}' "$tmp/${env}_${id#*/}.yaml"
  done | jq -s -c 'map(select(has("class")))')"
  class="$(jq -r '[.[].class] | unique | if length == 1 then .[0] else "" end' <<<"$ingresses")"
  group="$(jq -r '[.[].group] | unique | if length == 1 then (.[0] // "") else "" end' <<<"$ingresses")"
  assert "$env: its Ingresses name one class (${class:-not one}) and one group (${group:-not one})" test -n "$class" -a -n "$group"
  # Every IngressClass of the controller anywhere in the environment's add-ons: only this one, or another class
  # would reach the same ALB without the parameters.
  # (yq binds "," looser than "|": the two sources go in parentheses, or the List's items pass unfiltered)
  alb_classes="$(yq ea -N '((select(.kind == "List") | .items[]), select(.kind != "List")) | select(.kind == "IngressClass" and .spec.controller == "ingress.k8s.aws/alb") | .metadata.name' \
    "$tmp/addon_${env}_"*.yaml "$tmp/folder_${env}_"*.yaml 2>/dev/null | sort | tr '\n' ' ')"
  assert "$env: one IngressClass for the ALB controller, the one its Ingresses name (found: ${alb_classes:-none})" test "$alb_classes" = "$class "
  params="$(yq e -N -o=json -I0 "select(.kind == \"IngressClass\" and .metadata.name == \"$class\") | .spec.parameters // {}" "$classes")"
  [ -n "$params" ] || params="{}"
  assert "$env: IngressClass $class links its IngressClassParams" \
    test "$(jq -c '{apiGroup, kind, scope}' <<<"$params")" = '{"apiGroup":"elbv2.k8s.aws","kind":"IngressClassParams","scope":null}'
  pname="$(jq -r '.name // ""' <<<"$params")"
  spec="$(yq e -N -o=json -I0 "select(.kind == \"IngressClassParams\" and .metadata.name == \"$pname\") | .spec // {}" "$classes")"
  [ -n "$spec" ] || spec="{}"
  assert "$env: IngressClassParams ${pname:-?} admits Ingresses only in namespace $app_ns, by its name label" \
    test "$(jq -c '.namespaceSelector' <<<"$spec")" = "{\"matchLabels\":{\"kubernetes.io/metadata.name\":\"$app_ns\"}}"
  assert "$env: IngressClassParams ${pname:-?} puts every Ingress of the class in group ${group:-?}" \
    test "$(jq -r '.group.name // ""' <<<"$spec")" = "$group"
  # The old class annotation skips the parameters: the controller refuses its new uses (and the fence below, every use
  # outside the app namespace). Each flag is given once, so no later one overrides it (the last value wins), and the
  # class the controller serves is the one the fence keys on.
  lbc_args="$(yq ea -N -o=json -I0 '[select(.kind == "Deployment") | .spec.template.spec.containers[].args[]?]' "$out")"
  assert "$env/aws-load-balancer-controller: the controller refuses new uses of kubernetes.io/ingress.class (--disable-ingress-class-annotation=true, once)" \
    test "$(jq -c '[.[] | select(startswith("--disable-ingress-class-annotation"))]' <<<"$lbc_args")" = '["--disable-ingress-class-annotation=true"]'
  assert "$env/aws-load-balancer-controller: it serves class ${class:-?} (--ingress-class, once)" \
    test "$(jq -c '[.[] | select(test("^--ingress-class([= ]|$)"))]' <<<"$lbc_args")" = "[\"--ingress-class=${class:-?}\"]"
done
# The ALB's fence (platform/policies/alb-ingress-fence.yaml, ADR 0175): outside the app namespace, the API server refuses
# (Deny, and Fail when it can't decide) every Ingress written with the ALB's class, its old annotation, its own
# annotations or its finalizers, before the controller exists and whatever the controller's webhook does.
# Compared whole (every field but the messages), so a copy that matches less, spares more, or refuses less fails.
afence="$root/platform/policies/alb-ingress-fence.yaml"
assert "platform/policies/alb-ingress-fence.yaml: a policy and its binding, nothing else" \
  test "$(yq ea -N '[.kind] | sort | join(",")' "$afence")" = "ValidatingAdmissionPolicy,ValidatingAdmissionPolicyBinding"
assert "platform/policies/alb-ingress-fence.yaml: its binding denies, on every request the policy matches" \
  test "$(yq ea -N -o=json -I0 'select(.kind == "ValidatingAdmissionPolicyBinding") | {"name": .metadata.name, "spec": .spec}' "$afence")" = \
  '{"name":"alb-ingress-fence","spec":{"policyName":"alb-ingress-fence","validationActions":["Deny"]}}'
afence_want="$(jq -cnS --arg ns "$app_ns" --arg class "${class:-?}" '{"name": "alb-ingress-fence", "spec": {
  "failurePolicy": "Fail",
  "matchConstraints": {"resourceRules": [{"apiGroups": ["networking.k8s.io"], "apiVersions": ["*"],
    "operations": ["CREATE", "UPDATE"], "resources": ["ingresses", "ingresses/status"]}]},
  "matchConditions": [
    {"name": "outside-the-app-namespace", "expression": ("request.namespace != \"" + $ns + "\"")},
    {"name": "not-being-deleted", "expression": "!has(object.metadata.deletionTimestamp)"}],
  "variables": [
    {"name": "annotations", "expression": "has(object.metadata.annotations) ? object.metadata.annotations : {}"},
    {"name": "finalizers", "expression": "has(object.metadata.finalizers) ? object.metadata.finalizers : []"}],
  "validations": [
    ("!has(object.spec.ingressClassName) || object.spec.ingressClassName != \"" + $class + "\""),
    ("!(\"kubernetes.io/ingress.class\" in variables.annotations) || variables.annotations[\"kubernetes.io/ingress.class\"] != \"" + $class + "\""),
    "variables.annotations.all(k, !k.startsWith(\"alb.ingress.kubernetes.io/\"))",
    "variables.finalizers.all(f, !f.startsWith(\"group.ingress.k8s.aws/\") && !f.startsWith(\"ingress.k8s.aws/\"))"]}}')"
afence_got="$(yq ea -N -o=json -I0 'select(.kind == "ValidatingAdmissionPolicy") | {"name": .metadata.name, "spec": (.spec | .validations |= map(.expression))}' "$afence" | jq -cS .)"
assert "platform/policies/alb-ingress-fence.yaml: outside the app namespace ($app_ns), failing closed, on every Ingress and Ingress status created or updated, it refuses class ${class:-?}, the old class annotation naming it, the controller's annotations and its finalizers" \
  test "$afence_got" = "$afence_want"
assert "platform/policies/alb-ingress-fence.yaml: every refusal says why" \
  yq ea -e 'select(.kind == "ValidatingAdmissionPolicy") | [.spec.validations[] | (.message // "") != ""] | all' "$afence"
assert "an environment binds the ALB's class to the app namespace (environments with the controller: $lbc_envs)" test "$lbc_envs" -ge 1
# Kyverno's admission controller, now that two policies fail closed (ADR 0162): three replicas, Kyverno's minimum for
# a highly available admission controller; a PodDisruptionBudget on them that keeps one serving through a drain and
# never holds up one that isn't ready; no webhook forced to fail open over the policies' own choice; and its own
# namespace and kube-system outside every webhook it registers, so its pods can always restart. The server is one node:
# three replicas would go together, so it runs one, and no budget, which could only block (ADR 0188).
# kyverno_pdbs <PDB specs, one JSON per line> <the admission controller's pod labels, JSON>: the budgets that select
# those pods by exact labels, keep at least one available and always let an unready one go, one per line
kyverno_pdbs() {
  jq -c --argjson l "$2" 'select(.selector.matchExpressions == null and .selector.matchLabels != null and
    (.selector.matchLabels | to_entries | all(.value == $l[.key]))) |
    select((.minAvailable // 0) >= 1 and .maxUnavailable == null and .unhealthyPodEvictionPolicy == "AlwaysAllow")' <<<"$1"
}
# kyverno_excludes <the webhooks entry of Kyverno's ConfigMap, JSON>: its namespace selector leaves out both namespaces
kyverno_excludes() {
  jq -e '[.namespaceSelector.matchExpressions[]? | select(.key == "kubernetes.io/metadata.name" and .operator == "NotIn") |
    .values[]] | (index("kyverno") != null and index("kube-system") != null)' <<<"$1"
}
for out in "$tmp"/addon_*_kyverno.yaml; do
  [ -e "$out" ] || continue
  env="${out#"$tmp"/addon_}"; env="${env%_kyverno.yaml}"
  admission='select(.kind == "Deployment" and .metadata.name == "kyverno-admission-controller")'
  if [ "$env" = ovh ]; then want_replicas="== 1" want_pdbs=0; else want_replicas=">= 3" want_pdbs=1; fi
  assert "$env/kyverno: the admission controller's replicas are $want_replicas" \
    yq ea -e "[$admission | .spec.replicas $want_replicas] | [length == 1, all] | all" "$out"
  pod_labels="$(yq ea -o=json -I0 "$admission | .spec.template.metadata.labels" "$out")"
  pdbs="$(kyverno_pdbs "$(yq ea -o=json -I0 'select(.kind == "PodDisruptionBudget") | .spec' "$out")" "${pod_labels:-null}")"
  assert "$env/kyverno: PodDisruptionBudgets that keep an admission controller serving and let an unready one go (minAvailable, AlwaysAllow): $want_pdbs" \
    test -n "$pod_labels" -a "$(grep -c . <<<"$pdbs")" = "$want_pdbs"
  assert "$env/kyverno: no webhook is forced to fail open (--forceFailurePolicyIgnore=false on the admission controller)" \
    yq ea -e "[$admission | .spec.template.spec.containers[] | select(.name == \"kyverno\") | .args[] |
      select(test(\"^--forceFailurePolicyIgnore\"))] | join(\" \") == \"--forceFailurePolicyIgnore=false\"" "$out"
  # PolicyExceptions (ADR 0165): none at admission, and the background scan, which applies them whatever the first
  # flag says, reads them from Kyverno's own namespace only. The chart passes both flags to these three controllers.
  for ctl in admission background reports; do
    assert "$env/kyverno: its $ctl controller runs with --enablePolicyException=false --exceptionNamespace=kyverno" \
      yq ea -e "[select(.kind == \"Deployment\" and .metadata.name == \"kyverno-$ctl-controller\") | .spec.template.spec.containers[] |
        .args[]? | select(test(\"^--(enablePolicyException|exceptionNamespace)\"))] |
        join(\" \") == \"--enablePolicyException=false --exceptionNamespace=kyverno\"" "$out"
  done
  assert "$env/kyverno: its webhooks leave out its own namespace and kube-system" \
    kyverno_excludes "$(yq ea -N 'select(.kind == "ConfigMap" and .metadata.name == "kyverno") | .data.webhooks' "$out")"
done
# Kyverno's pods send only DNS and calls to the API server (deploy/platform/kyverno-network, #78): wherever Kyverno
# runs, one egress policy covers every pod in its namespace, with exactly those two rules. Any other destination, a
# port range, a rule with no "to" or no "ports" (everywhere, every port) reads differently here and fails.
# Each rendered file is read as Argo CD applies it: a List's items are objects of their own, and YAML merge keys are
# applied (with --yaml-fix-merge-anchor-to-spec, as Kubernetes' YAML reader does), so neither can hide a rule.
kyverno_docs='explode(.) | ((select(.kind == "List") | .items[]), select(.kind != "List"))'
kyverno_egress() { # kyverno_egress <rendered folder>: its objects' kinds, then each policy and its rules, sorted
  # shellcheck disable=SC2016 # ${1} is yq's capture group, not the shell's
  yq ea -N --yaml-fix-merge-anchor-to-spec=true '['"$kyverno_docs"'] as $d | (($d | map(.kind) | sort | join(",")),
    ($d | .[] | select(.kind == "NetworkPolicy") | ((.metadata.namespace + " " + (.spec | keys | sort | join(",")) + " " +
    (.spec.podSelector | to_json(0)) + " " + (.spec.policyTypes | join(","))), ([.spec.egress[] |
    ((.to // ["none"]) | map(select(. == "none") // (
      if has("ipBlock") then "ip:" + .ipBlock.cidr + (.ipBlock.except // [] | join(",") | sub("^(.)", "!${1}"))
      else "sel:" + ((.namespaceSelector.matchLabels // {}) | to_entries | map(.key + "=" + .value) | join(",")) + "/" +
        ((.podSelector.matchLabels // {}) | to_entries | map(.key + "=" + .value) | join(",")) end)) | sort | join(" ")) +
    " -> " + ((.ports // [{"protocol": "any"}]) | map(.protocol + "/" + (.port // "any" | tostring) +
      (.endPort // "" | tostring | sub("^(.)", "-${1}"))) | sort | join(","))] | sort | join("; ")))))' "$1"
}
kyverno_egress_want="NetworkPolicy
kyverno egress,podSelector,policyTypes {} Egress
ip:10.0.0.0/8 ip:172.16.0.0/12 ip:192.168.0.0/16 -> TCP/443,TCP/6443; sel:kubernetes.io/metadata.name=kube-system/k8s-app=kube-dns -> TCP/53,UDP/53"
for env in "${environments[@]}"; do
  [ -e "$envs/$env/platform/kyverno.yaml" ] || continue
  assert "$env/kyverno-network: Kyverno's egress policy is an add-on of this environment, into kyverno" \
    test "$(yq '.manifests + " " + .namespace' "$envs/$env/platform/kyverno-network.yaml" 2>/dev/null)" = "deploy/platform/kyverno-network kyverno"
  got="$(kyverno_egress "$tmp/folder_${env}_kyverno-network.yaml" 2>&1)"
  shown=""
  [ "$got" = "$kyverno_egress_want" ] || shown=" (got: ${got//$'\n'/ | })"
  assert "$env/kyverno-network: one object, a policy on every pod in kyverno, egress to kube-dns on 53 and the API server on 443 and 6443 only$shown" \
    test "$got" = "$kyverno_egress_want"
  # NetworkPolicies add up: another one with egress in kyverno, from any add-on, would widen this one. Only
  # kyverno-network's own kyverno-egress is left out; another add-on's object of that name is counted like any other.
  egress_extra=()
  for f in "$envs/$env"/platform/*.yaml; do
    a="$(yq '.addon' "$f")" ns="$(yq '.namespace' "$f")"
    own='false'
    [ "$a" != kyverno-network ] || own='.metadata.name == "kyverno-egress"'
    for out in "$tmp/addon_${env}_$a.yaml" "$tmp/folder_${env}_$a.yaml"; do
      [ -e "$out" ] || continue
      egress_found="$(yq ea -N --yaml-fix-merge-anchor-to-spec=true "$kyverno_docs | select(.kind == \"NetworkPolicy\" and
        (.metadata.namespace // \"$ns\") == \"kyverno\" and
        (((.spec.policyTypes // []) | contains([\"Egress\"])) or (.spec | has(\"egress\"))) and (($own) | not)) |
        \"$a/\" + .metadata.name" "$out")" || egress_found="$a: unreadable"
      [ -z "$egress_found" ] || { mapfile -t egress_list <<<"$egress_found"; egress_extra+=("${egress_list[@]}"); }
    done
  done
  assert "$env/kyverno-network: no other add-on's NetworkPolicy lets Kyverno's pods out${egress_extra[*]:+ (not: ${egress_extra[*]})}" \
    test "${#egress_extra[@]}" = 0
  # The policy limits where Kyverno connects. Kyverno could still widen it through the API: no Kyverno role may
  # create, change or delete NetworkPolicies (the chart's default lets the background controller, for generate rules).
  # And a pod on the host's network is outside every NetworkPolicy, so none of Kyverno's may be.
  kout="$tmp/addon_${env}_kyverno.yaml"
  np_writers="$(yq ea -N -o=json -I0 --yaml-fix-merge-anchor-to-spec=true "$kyverno_docs | select(.kind == \"ClusterRole\" or .kind == \"Role\")" "$kout" |
    jq -r '.metadata.name as $n | .rules[]? | select(((.apiGroups // []) | any(. == "networking.k8s.io" or . == "*")) and
      ((.resources // []) | any(. == "networkpolicies" or . == "*")) and
      ((.verbs // []) | any(. == "create" or . == "update" or . == "patch" or . == "delete" or . == "deletecollection" or . == "*"))) |
      $n + " [" + (.verbs | join(",")) + "]"')" || np_writers="$kout: unreadable"
  assert "$env/kyverno: no Kyverno role can create, change or delete NetworkPolicies${np_writers:+ (not: ${np_writers//$'\n'/ | })}" \
    test -z "$np_writers"
  hostnet="$(yq ea -N --yaml-fix-merge-anchor-to-spec=true "$kyverno_docs | select(.spec.template.spec.hostNetwork == true or
    .spec.jobTemplate.spec.template.spec.hostNetwork == true or .spec.hostNetwork == true) | .kind + \"/\" + .metadata.name" "$kout")" ||
    hostnet="$kout: unreadable"
  assert "$env/kyverno: no Kyverno pod uses the host's network, where no NetworkPolicy reaches${hostnet:+ (not: ${hostnet//$'\n'/ | })}" \
    test -z "$hostnet"
done
# KEDA (ADR 0101): its CRDs are never pruned (deleting the ScaledObject CRD deletes every ScaledObject and their
# HPAs), and kube-system, which its project allows for one RoleBinding, gets that one: the metrics server's
# read of the API server's client CA. Anything else of KEDA's there would land in the cluster's own namespace.
# project_lists_kinds <id> <project> <rendered file...>: each kind the files render, namespaced or cluster-wide, is in
# the project's lists, which are what Argo CD syncs.
project_lists_kinds() {
  local id=$1 project=$2 allowed kinds unlisted
  shift 2
  # Both lists inside the select: "," binds looser than "|", so a bare second list would be every project's
  allowed="$(yq "select(.metadata.name == \"$project\") | ((.spec.namespaceResourceWhitelist[] | \"namespaced \" + .group + \"/\" + .kind),
    (.spec.clusterResourceWhitelist[] | \"cluster \" + .group + \"/\" + .kind))" "$projects")"
  # "<scope> <group>/<kind>" for each kind it renders. A chart may leave a namespaced object's namespace out (Argo CD
  # puts it in the Application's), so the scope comes from Kubernetes' cluster-scoped kinds, not from the object.
  # Read on its own first: an empty list would pass as "nothing unlisted". (yq, not yq ea: with every document at
  # once, "+" pairs each one's fields with every other's.)
  local cluster_kinds=" APIService ClusterRole ClusterRoleBinding CustomResourceDefinition IngressClass MutatingWebhookConfiguration Namespace PersistentVolume PriorityClass StorageClass ValidatingAdmissionPolicy ValidatingAdmissionPolicyBinding ValidatingWebhookConfiguration "
  kinds="$(yq -N 'select(.kind != null) | (.apiVersion + " " + .kind)' "$@" |
    while read -r api kind; do
      group=""
      [[ $api == */* ]] && group="${api%/*}"
      if [[ $cluster_kinds == *" $kind "* ]]; then echo "cluster $group/$kind"; else echo "namespaced $group/$kind"; fi
    done | sort -u)"
  unlisted="$(grep -vxF -f <(printf '%s\n' "$allowed") <<<"$kinds")"
  # shellcheck disable=SC2016 # the inner bash's own $1 and $2, not this shell's
  assert "$id: its project lists every kind it renders ($(grep -c . <<<"$kinds") kinds)${unlisted:+ (not: $(tr '\n' ';' <<<"$unlisted"))}" \
    bash -c '[ -n "$1" ] && [ -z "$2" ]' _ "$kinds" "$unlisted"
}
keda_renders=0
for out in "$tmp"/addon_*_keda.yaml; do
  [ -e "$out" ] || continue
  keda_renders=$((keda_renders + 1))
  env="${out#"$tmp"/addon_}"
  env="${env%_keda.yaml}"
  unguarded="$(yq ea -N 'select(.kind == "CustomResourceDefinition") | select((.metadata.annotations["argocd.argoproj.io/sync-options"] // "") | test("(^|,)Prune=false(,|$)") | not) | .metadata.name' "$out")"
  assert "$env/keda: every CRD it renders carries Prune=false${unguarded:+ (not: $(tr '\n' ' ' <<<"$unguarded"))}" test -z "$unguarded"
  assert "$env/keda: it renders the ScaledObject CRD (crds.install)" \
    test "$(yq ea -N 'select(.kind == "CustomResourceDefinition") | .metadata.name' "$out" | grep -cx scaledobjects.keda.sh)" = 1
  # in_ns <namespace>: what KEDA renders there, one line each
  in_ns() { yq ea -N "select(.metadata.namespace == \"$1\") | .kind + \"/\" + .metadata.name + \" -> \" + .roleRef.kind + \"/\" + .roleRef.name + \" for \" + (.subjects | map(.namespace + \"/\" + .name) | join(\",\"))" "$out"; }
  in_kube_system="$(in_ns kube-system)"
  assert "$env/keda: in kube-system only the metrics server's auth-reader RoleBinding (${in_kube_system//$'\n'/; })" \
    test "$in_kube_system" = "RoleBinding/keda-operator-auth-reader -> Role/extension-apiserver-authentication-reader for keda/keda-metrics-server"
  # It watches the app namespace only: its operator's wide ClusterRole is bound there and in its own namespace,
  # by RoleBindings, never cluster-wide.
  in_rarebit="$(in_ns rarebit)"
  assert "$env/keda: in rarebit only the operator's RoleBinding (${in_rarebit//$'\n'/; })" \
    test "$in_rarebit" = "RoleBinding/keda-operator -> ClusterRole/keda-operator for keda/keda-operator"
  bound="$(yq ea -N 'select(.kind == "ClusterRoleBinding" and .roleRef.name == "keda-operator") | .metadata.name' "$out")"
  assert "$env/keda: the operator's ClusterRole is bound in no ClusterRoleBinding${bound:+ (is: $bound)}" test -z "$bound"
  # KEDA reads Secrets in its own namespace only (its certificates), scales Deployments and StatefulSets only,
  # and mints no service account tokens.
  wide="$(yq ea -N 'select(.kind == "ClusterRole") | .rules[].resources[]?' "$out" | grep -xE 'secrets|\*|\*/scale|serviceaccounts/token' | sort -u)"
  assert "$env/keda: no ClusterRole of its grants Secrets, every kind's scale or tokens${wide:+ (does: $(tr '\n' ' ' <<<"$wide"))}" test -z "$wide"
  # The operator runs as the service account its fence names (platform/policies/keda-operator-fence.yaml, ADR 0105):
  # a chart that renamed it would leave the fence matching nobody.
  operator_sa="$(yq ea -N 'select(.kind == "Deployment" and .metadata.name == "keda-operator") | .metadata.namespace + ":" + .spec.template.spec.serviceAccountName' "$out")"
  assert "$env/keda: the operator runs as keda/keda-operator, the account its fence matches (is: ${operator_sa:-none})" \
    yq ea -e "select(.kind == \"ValidatingAdmissionPolicy\") | [.spec.matchConditions[].expression] | any_c(. == \"request.userInfo.username == \\\"system:serviceaccount:${operator_sa}\\\"\")" \
    "$root/platform/policies/keda-operator-fence.yaml"
  # The one APIService is the external metrics API, served by its metrics server over verified TLS, and its webhooks
  # check KEDA's own kinds only. (Its operator may patch every APIService and webhook, by its ClusterRole, to inject
  # its certificate; the fence lets it change only the CA of these two, ADR 0105.)
  assert "$env/keda: one APIService, external.metrics.k8s.io, from keda/keda-operator-metrics-apiserver, TLS verified" \
    test "$(yq ea -N 'select(.kind == "APIService") | .metadata.name + " " + .spec.service.namespace + "/" + .spec.service.name + " " + ((.spec.insecureSkipTLSVerify // false) | tostring)' "$out")" = \
    "v1beta1.external.metrics.k8s.io keda/keda-operator-metrics-apiserver false"
  groups="$(yq ea -N 'select(.kind == "ValidatingWebhookConfiguration") | .webhooks[].rules[].apiGroups[]' "$out" | sort -u | tr '\n' ' ')"
  assert "$env/keda: its webhooks check KEDA's own API groups only (${groups:-none})" test "$groups" = "eventing.keda.sh keda.sh "
  # The external metrics API stays up while a node is drained (ADR 0112): two metrics server pods, spread over
  # nodes, and a PodDisruptionBudget over those pods that keeps one.
  ms='select(.kind == "Deployment" and .metadata.name == "keda-operator-metrics-apiserver")'
  assert "$env/keda: its metrics server runs 2 pods, spread over nodes by their own label" yq ea -e "$ms | ((.spec.replicas == 2) and
    (.spec.template.spec.topologySpreadConstraints[0].topologyKey == \"kubernetes.io/hostname\") and
    (.spec.template.spec.topologySpreadConstraints[0].labelSelector.matchLabels.app == .spec.template.metadata.labels.app))" "$out"
  pdb="$(yq ea -N "select(.kind == \"PodDisruptionBudget\") | .metadata.name + \" \" + (.spec.minAvailable // \"-\" | tostring) + \" \" + .spec.selector.matchLabels.app" "$out")"
  assert "$env/keda: one PodDisruptionBudget, which keeps 1 metrics server pod (${pdb:-none})" \
    test "$pdb" = "keda-operator-metrics-apiserver 1 keda-operator-metrics-apiserver"
  # Argo CD syncs only the kinds a project lists: each kind KEDA renders, namespaced or cluster-wide, is in the keda
  # project's lists. (A kind missing there passes every check above and fails the sync.)
  project_lists_kinds "$env/keda" keda "$out"
done
for env in "${environments[@]}"; do
  has_keda "$env" && assert "$env: KEDA rendered and checked" test -e "$tmp/addon_${env}_keda.yaml"
done
# Logs (ADR 0139): Alloy reads the game's and the validator's logs through the Kubernetes API and sends them to
# Loki. The privacy notice (apps/web/src/locales/he.ts, legal) says which pods' logs are collected and for how
# long, so the render must say the same. Alloy's rights are one Role in rarebit (list pods, read their logs),
# bound to it alone, and neither chart has anything cluster-wide. Loki has no authentication (one tenant), so
# its NetworkPolicy is what keeps everyone but Alloy, Grafana and Prometheus out.
# selector <jq of one object> <file...>: that object's pod selector, as one line of JSON; nothing when it has
# matchExpressions too (one that no pod meets selects no pod, and leaves open the pod it was meant for)
selector() { yq ea -N -o=json -I=0 "select($1) | .spec.podSelector | select(has(\"matchExpressions\") | not) | .matchLabels" "${@:2}"; }
# pod_labels <jq of one workload> <file...>: its pods' labels, as one line of JSON
pod_labels() { yq ea -N -o=json -I=0 "select($1) | .spec.template.metadata.labels" "${@:2}"; }
# matches <selector JSON> <labels JSON>: the selector names a label or more, and the pod has each of them
matches() {
  [ -n "$1" ] && [ -n "$2" ] && jq -en --argjson s "$1" --argjson l "$2" '($s | length > 0) and ($s | to_entries | all(.value == $l[.key]))' >/dev/null
}
# ingress <jq of one NetworkPolicy> <file>: its ingress rules, sorted, each "<peers>@<ports>". A peer is
# "<namespace>/<app.kubernetes.io/name>" (logging, its own namespace, for a pod selector alone), "ANY" for a
# namespace or a name it doesn't pin to one, and "ANY" alone for one that names no pod (an ipBlock) or for a rule
# with no "from" or an empty one (Kubernetes reads both as everyone). Ports are "<port>/<protocol>", "all" for none.
ingress() {
  yq e -N "select($1)"' | .spec.ingress[] |
    ([(if ((.from // []) | length) == 0 then [{}] else .from end)[] |
      if (has("podSelector") or has("namespaceSelector")) then
        ((if has("namespaceSelector") then (.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] // "ANY") else "logging" end) + "/" +
          (.podSelector.matchLabels["app.kubernetes.io/name"] // "ANY"))
      else "ANY" end] | sort | unique | join("+")) + "@" +
    (if ((.ports // []) | length) == 0 then "all" else
      ([.ports[] | (.port | to_string) + "/" + (.protocol // "TCP") + (if has("endPort") then "-" + (.endPort | to_string) else "" end)] |
        sort | unique | join("+")) end)' "$2" | sort | paste -sd, -
}
# The logging project may write into the app namespace (Alloy's Role there), and the checks below read only Loki's
# and Alloy's renders: so those are the project's only add-ons, both in namespace logging.
for env in "${environments[@]}"; do
  files=("$envs/$env"/platform/*.yaml)
  [ -e "${files[0]}" ] || continue
  users="$(yq e -N 'select(.appProject == "logging") | (filename | sub(".*/"; "")) + " in " + .namespace' "${files[@]}" | sort | paste -sd, -)"
  [ -z "$users" ] || assert "$env: the logging project's add-ons are Loki and Alloy, in namespace logging ($users)" \
    test "$users" = "alloy.yaml in logging,loki.yaml in logging"
done
for out in "$tmp"/addon_*_alloy.yaml; do
  [ -e "$out" ] || continue
  env="${out#"$tmp"/addon_}"
  env="${env%_alloy.yaml}"
  loki="$tmp/addon_${env}_loki.yaml"
  assert "$env: Alloy sends to Loki, which runs there too" test -s "$loki"
  [ -s "$loki" ] || continue
  wide="$(yq e -N 'select(.kind == "ClusterRole" or .kind == "ClusterRoleBinding" or .kind == "CustomResourceDefinition") | .kind + "/" + .metadata.name' "$out" "$loki")"
  assert "$env/logging: no ClusterRole, ClusterRoleBinding or CRD${wide:+ (has: $(tr '\n' ' ' <<<"$wide"))}" test -z "$wide"
  in_rarebit="$(yq e -N 'select(.metadata.namespace == "rarebit") | .kind + "/" + .metadata.name' "$out" "$loki" | sort | paste -sd, -)"
  assert "$env/logging: in rarebit only Alloy's Role and RoleBinding (${in_rarebit:-none})" test "$in_rarebit" = "Role/alloy,RoleBinding/alloy"
  binding="$(yq e -N 'select(.kind == "RoleBinding") | .metadata.namespace + ": " + .roleRef.kind + "/" + .roleRef.name + " for " + (.subjects | map(.kind + " " + .namespace + "/" + .name) | join(","))' "$out" "$loki")"
  assert "$env/logging: the one RoleBinding gives Role/alloy to Alloy's service account (${binding:-none})" \
    test "$binding" = "rarebit: Role/alloy for ServiceAccount logging/alloy"
  rules="$(yq e -N 'select(.kind == "Role" and .metadata.name == "alloy") | .rules[] | "[" + (.apiGroups | join(",")) + "] " + (.resources | sort | join(",")) + ": " + (.verbs | sort | join(","))' "$out" | sort | paste -sd';' -)"
  assert "$env/alloy: its Role lists pods and reads their logs, nothing else (${rules:-none})" \
    test "$rules" = "[] pods/log: get;[] pods: get,list,watch"
  # What it collects: the pods of the app namespace named game, validator and validator-migrate, through the API,
  # and nothing else (not the web server's access log, which holds addresses; not a node's files).
  cfg="$(yq e -N 'select(.kind == "ConfigMap" and .metadata.name == "alloy") | .data["config.alloy"]' "$out")"
  # Every component (a labelled block): pods from the API, their logs, a level label, one write to Loki. Nothing
  # else reads, sends or loads config (an otelcol exporter, a prometheus.remote_write, an import.git module).
  components="$(grep -oE '^\s*[a-z_]+(\.[a-z_]+)*\s+"[^"]*"\s*\{' <<<"$cfg" | sed -E 's/\s+"[^"]*"\s*\{$//; s/^\s+//' | sort | paste -sd, -)"
  assert "$env/alloy: its components read pods' logs from the API and write them to Loki, nothing else (${components:-none})" \
    test "$components" = "discovery.kubernetes,discovery.relabel,loki.process,loki.source.kubernetes,loki.write"
  # shellcheck disable=SC2016 # the inner bash's own $1, not this shell's
  assert "$env/alloy: the app namespace's game, validator and validator-migrate pods only" bash -c '
    grep -qE "^\s*names\s*=\s*\[\"rarebit\"\]\s*$" <<<"$1" && [ "$(grep -cE "^\s*names\s*=" <<<"$1")" = 1 ] &&
    grep -qE "^\s*label\s*=\s*\"app\.kubernetes\.io/name in \(game,validator,validator-migrate\)\"\s*$" <<<"$1" &&
    [ "$(grep -cE "^\s*(label|field)\s*=" <<<"$1")" = 1 ]' _ "$cfg"
  # every line that sets a URL (url, proxy_url; a quoted value or a function's), not just the quoted ones
  urls="$(grep -E 'url\s*=' <<<"$cfg" | sed -E 's/^\s+//; s/\s+$//' | paste -sd, -)"
  assert "$env/alloy: it sends to Loki in the cluster and nowhere else (${urls:-none})" \
    test "$urls" = 'url = "http://loki.logging.svc.cluster.local:3100/loki/api/v1/push"'
  assert "$env/alloy: one replica, no hostPath, no usage report" yq e -e 'select(.kind == "Deployment" and .metadata.name == "alloy") |
    ((.spec.replicas == 1) and ([.spec.template.spec.volumes[] | select(has("hostPath"))] | length == 0) and
    (.spec.template.spec.containers[] | select(.name == "alloy") | .args | contains(["--disable-reporting"])))' "$out"
  # Who reaches Loki: Alloy (writes), Grafana (reads), Prometheus (its metrics, same port) and Loki itself (its
  # components call each other). Ingress only, like the cluster's other policies (ADR 0108).
  np='.kind == "NetworkPolicy" and .metadata.name == "loki"'
  loki_pods="$(pod_labels '.kind == "StatefulSet" and .metadata.name == "loki"' "$loki")"
  alloy_pods="$(pod_labels '.kind == "Deployment" and .metadata.name == "alloy"' "$out")"
  assert "$env/loki: its NetworkPolicy covers ingress" yq e -e "select($np) | ((.spec.policyTypes | length == 1) and (.spec.policyTypes[0] == \"Ingress\"))" "$loki"
  assert "$env/loki: its NetworkPolicy selects the Loki pod" matches "$(selector "$np" "$loki")" "$loki_pods"
  who="$(ingress "$np" "$loki")"
  assert "$env/loki: only Alloy, Grafana, Prometheus and Loki itself reach it, on Loki's port but for itself (${who:-none})" \
    test "$who" = "logging/alloy@3100/TCP,logging/loki@all,monitoring/grafana+monitoring/prometheus@3100/TCP"
  assert "$env/loki: the Alloy it lets in is the Alloy that runs" matches \
    "$(yq e -N -o=json -I=0 "select($np) | .spec.ingress[].from[]? | select(.podSelector.matchLabels[\"app.kubernetes.io/name\"] == \"alloy\") | .podSelector.matchLabels" "$loki")" \
    "$alloy_pods"
  # Alloy's HTTP port serves its metrics and its UI (its config, each component's state) with no authentication
  np_alloy='.kind == "NetworkPolicy" and .metadata.name == "alloy"'
  assert "$env/alloy: its NetworkPolicy covers ingress" yq e -e "select($np_alloy) | ((.spec.policyTypes | length == 1) and (.spec.policyTypes[0] == \"Ingress\"))" "$out"
  assert "$env/alloy: its NetworkPolicy selects the Alloy pod" matches "$(selector "$np_alloy" "$out")" "$alloy_pods"
  who="$(ingress "$np_alloy" "$out")"
  assert "$env/alloy: only Prometheus reaches it, on its HTTP port (${who:-none})" test "$who" = "monitoring/prometheus@12345/TCP"
  # Policies add up: one more that selects either pod would let in more than these two say
  nps="$(yq e -N 'select(.kind == "NetworkPolicy") | .metadata.name' "$out" "$loki" | sort | paste -sd, -)"
  assert "$env/logging: two NetworkPolicies, Loki's and Alloy's (${nps:-none})" test "$nps" = "alloy,loki"
  # Kept 24 h (the notice says up to two days, with the compactor's delay), deleted only by retention (no delete
  # API), no usage report, and the volume goes with the StatefulSet, which prod's teardown deletes (platform/env.sh down).
  lcfg="$(yq e -N 'select(.kind == "ConfigMap" and .metadata.name == "loki") | .data["config.yaml"]' "$loki")"
  assert "$env/loki: retention 24 h, enforced by its compactor; no delete API; no usage report" yq -e '(.limits_config.retention_period == "24h") and
    (.compactor.retention_enabled == true) and (.limits_config.deletion_mode == "disabled") and (.analytics.reporting_enabled == false)' <<<"$lcfg"
  assert "$env/loki: one replica, and its volume is deleted with its StatefulSet" yq e -e 'select(.kind == "StatefulSet" and .metadata.name == "loki") |
    ((.spec.replicas == 1) and (.spec.persistentVolumeClaimRetentionPolicy.whenDeleted == "Delete"))' "$loki"
  # The restricted Pod Security Standard refuses these at admission; here a values change fails before it ships
  containers='select(.kind == "Deployment" or .kind == "StatefulSet") | .spec.template.spec | (.initContainers[]?, .containers[])'
  n="$(yq e -N "$containers | .name" "$out" "$loki" | grep -c .)"
  bad="$(yq e -N "$containers"' | select(((.securityContext.allowPrivilegeEscalation == false) and (.securityContext.readOnlyRootFilesystem == true) and
    ((.securityContext.capabilities.drop // []) | contains(["ALL"]))) | not) | .name' "$out" "$loki")"
  assert "$env/logging: its $n containers run without privilege escalation or capabilities, on a read-only root${bad:+ (not: $(tr '\n' ' ' <<<"$bad"))}" \
    test -z "$bad" -a "$n" -gt 0
  svc="$(yq e -N 'select(.kind == "Service" and (((.spec.type // "ClusterIP") != "ClusterIP") or ((.spec.externalIPs // []) | length > 0))) | .metadata.name' "$out" "$loki")"
  assert "$env/logging: its Services are reachable inside the cluster only${svc:+ (not: $(tr '\n' ' ' <<<"$svc"))}" test -z "$svc"
  token="$(yq e -N 'select(.kind == "ServiceAccount" and .metadata.name == "loki") | .automountServiceAccountToken' "$loki")/$(yq e -N 'select(.kind == "StatefulSet" and .metadata.name == "loki") | .spec.template.spec.automountServiceAccountToken' "$loki")"
  assert "$env/loki: no service account token in its pod ($token)" test "$token" = "false/false"
  project_lists_kinds "$env/logging" logging "$out" "$loki"
done
for env in "${environments[@]}"; do
  if [ -e "$envs/$env/platform/alloy.yaml" ] || [ -e "$envs/$env/platform/loki.yaml" ]; then
    assert "$env: Loki and Alloy rendered and checked" test -e "$tmp/addon_${env}_alloy.yaml" -a -e "$tmp/addon_${env}_loki.yaml"
  fi
done
assert "Grafana has Loki in the logging namespace as a data source" yq -e '[.grafana.additionalDataSources[] | select(.type == "loki") |
  .url] | ((length == 1) and (.[0] == "http://loki.logging.svc.cluster.local:3100"))' "$root/deploy/platform/kube-prometheus-stack/values.yaml"
# A slow Grafana takes nothing with it: it's in no earlier sync wave than Prometheus and Alertmanager, which would wait
# for it, and its first start has 10 minutes before the liveness probe counts.
for env in "${environments[@]}"; do
  out="$tmp/addon_${env}_kube-prometheus-stack.yaml"
  [ -e "$envs/$env/platform/kube-prometheus-stack.yaml" ] || continue
  grafana="$(yq ea -o=json -I=0 'select((.kind == "Deployment" and .metadata.name == "*-grafana") or .kind == "Prometheus" or .kind == "Alertmanager")' "$out")"
  waves="$(jq -rs 'map("\(.kind)=\(.metadata.annotations["argocd.argoproj.io/sync-wave"] // "0")") | sort | join(" ")' <<<"$grafana")"
  assert "$env: Prometheus and Alertmanager don't wait for Grafana (sync waves: ${waves:-none})" test "$waves" = "Alertmanager=2 Deployment=2 Prometheus=2"
  budget="$(jq -s '[.[] | select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "grafana") | .startupProbe |
    select(.httpGet.path == "/api/health") | .periodSeconds * .failureThreshold] | add // 0' <<<"$grafana")"
  assert "$env: Grafana has 10 minutes to start before its liveness probe counts (${budget:-0} s)" test "${budget:-0}" -ge 600
  room="$(jq -rs '[.[] | select(.kind == "Deployment") | .spec.template.spec.containers[] | select(.name == "grafana") | .resources.limits.memory] | join(" ")' <<<"$grafana")"
  assert "$env: Grafana's memory limit has room for its 490 MB program (${room:-none})" test "$room" = 768Mi
done

# Traefik, the ingress controller of kind (ADR 0166) and of the server (ADR 0187): it reads the namespaces it serves and nothing else. The chart's own
# RBAC is off; its values hold a ClusterRole with the two cluster-scoped kinds Traefik watches (IngressClasses,
# Nodes) and, in each namespace it serves, a Role with what its Ingress provider reads there. Traefik watches the
# Secrets of every namespace it serves, so a role that reads Secrets cluster-wide, or in a namespace it doesn't
# serve, fails here, as does an empty list (every namespace).
for env in "${environments[@]}"; do
  files=("$envs/$env"/platform/*.yaml)
  [ -e "${files[0]}" ] || continue
  users="$(yq e -N 'select(.appProject == "traefik") | (filename | sub(".*/"; "")) + " in " + .namespace' "${files[@]}" | sort | paste -sd, -)"
  [ -z "$users" ] || assert "$env: the traefik project's one add-on is Traefik, in namespace traefik ($users)" test "$users" = "traefik.yaml in traefik"
done
for out in "$tmp"/addon_*_traefik.yaml; do
  [ -e "$out" ] || continue
  env="${out#"$tmp"/addon_}"
  env="${env%_traefik.yaml}"
  targs="$(yq e -N 'select(.kind == "Deployment" and .metadata.name == "traefik") | .spec.template.spec.containers[] | select(.name == "traefik") | .args[]' "$out")"
  served="$(sed -n 's/^--providers[.]kubernetesingress[.]namespaces=//p' <<<"$targs")"
  assert "$env/traefik: it serves a list of namespaces, not every one (${served:-every namespace})" test -n "$served"
  # Every rule of every role in the render, as "<namespace, or cluster> [<groups>] <resources>: <verbs>"
  # shellcheck disable=SC2016 # yq's own $ns
  got="$(yq e -N 'select(.kind == "ClusterRole" or .kind == "Role") | (.metadata.namespace // "cluster") as $ns | .rules[] |
    $ns + " [" + (.apiGroups | join(",")) + "] " + (.resources | sort | join(",")) + ": " + (.verbs | sort | join(","))' "$out" | LC_ALL=C sort)"
  want="$({
    echo "cluster [] nodes: list,watch"
    echo "cluster [networking.k8s.io] ingressclasses: list,watch"
    for ns in ${served//,/ }; do
      echo "$ns [] secrets,services: list,watch"
      echo "$ns [discovery.k8s.io] endpointslices: list,watch"
      echo "$ns [networking.k8s.io] ingresses/status: update"
      echo "$ns [networking.k8s.io] ingresses: list,watch"
    done
  } | LC_ALL=C sort)"
  assert "$env/traefik: IngressClasses and Nodes cluster-wide, and in each namespace it serves ($served) only what it reads there$(
    [ "$got" = "$want" ] || printf ' (- wanted, + got: %s)' "$(diff <(echo "$want") <(echo "$got") | sed -n 's/^</-/p; s/^>/+/p' | paste -sd';' -)")" \
    test "$got" = "$want"
  # A rule on secrets, or on every resource ("*"), in the core group or every group. yq reads a string with * in it
  # as a pattern (. == "*" is true for anything), so the wildcard itself is matched with test().
  assert "$env/traefik: no ClusterRole reads Secrets" \
    test -z "$(yq e -N 'select(.kind == "ClusterRole") | .rules[] | select((.resources | any_c((. == "secrets") or test("^[*]$"))) and (.apiGroups | any_c((. == "") or test("^[*]$")))) | .resources | join(",")' "$out")"
  # An aggregationRule makes Kubernetes replace a role's rules with those of every ClusterRole its selector matches
  # (edit's, say), so the rules checked above would not be the ones that apply.
  assert "$env/traefik: no role of its takes other roles' rules (aggregationRule)" \
    test -z "$(yq e -N 'select((.kind == "ClusterRole" or .kind == "Role") and .aggregationRule != null) | .metadata.name' "$out")"
  binds="$(yq e -N 'select(.kind == "ClusterRoleBinding" or .kind == "RoleBinding") | .kind + " " + (.metadata.namespace // "cluster") + "/" + .metadata.name + " -> " +
    .roleRef.kind + "/" + .roleRef.name + " <- " + ([.subjects[] | .kind + " " + (.namespace // "") + "/" + .name] | join(","))' "$out" | LC_ALL=C sort)"
  want="$({
    echo "ClusterRoleBinding cluster/traefik -> ClusterRole/traefik <- ServiceAccount traefik/traefik"
    for ns in ${served//,/ }; do echo "RoleBinding $ns/traefik -> Role/traefik <- ServiceAccount traefik/traefik"; done
  } | LC_ALL=C sort)"
  assert "$env/traefik: each role bound to Traefik's account alone" test "$binds" = "$want"
  outside="$(yq e -N 'select(.metadata.namespace != null and .metadata.namespace != "traefik") | .kind + " " + .metadata.namespace + "/" + .metadata.name' "$out" | LC_ALL=C sort | paste -sd, -)"
  want="$(for ns in ${served//,/ }; do echo "Role $ns/traefik"; echo "RoleBinding $ns/traefik"; done | LC_ALL=C sort | paste -sd, -)"
  assert "$env/traefik: outside its namespace, only its Role and RoleBinding in each namespace it serves (${outside:-none})" test "$outside" = "$want"
  # Every namespace it serves must exist: the app's, and preview-routes, which it makes itself.
  assert "$env/traefik: it makes preview-routes, the previews' routes (ADR 0166)" \
    test "$(yq e -N 'select(.kind == "Namespace") | .metadata.name' "$out" | paste -sd, -)" = preview-routes
  assert "$env/traefik: it serves the app namespace and preview-routes ($served)" test "$served" = rarebit,preview-routes
  # disableClusterScopeResources would stop the IngressClass lookup, and with it every Ingress that names its class.
  # shellcheck disable=SC2016 # the inner bash's own $1, not this shell's
  assert "$env/traefik: IngressClasses read, and no CRD provider" \
    bash -c 'grep -q -- "--providers.kubernetesingress" <<<"$1" &&
      ! grep -q -- "--providers.kubernetescrd\|disableClusterScopeResources\|disableIngressClassLookup" <<<"$1"' _ "$targs"
  # Only kind runs previews (deploy/kind/kind.sh), so only there may a route lead to a Service that names a host
  assert "$env/traefik: ExternalName backends (a preview's route) on kind only" \
    test "$(grep -cx -- '--providers.kubernetesingress.allowExternalNameServices=true' <<<"$targs")" = "$([ "$env" = kind ] && echo 1 || echo 0)"
  project_lists_kinds "$env/traefik" traefik "$out"
done
# The server's way in (ADR 0187): Traefik on NodePorts 80 and 443, the only ports the fence and ufw open besides SSH.
# Each check is one of the things the ALB does in prod, or one a wrong value would break without an error.
server="$root/platform/server"
server_traefik="$tmp/addon_ovh_traefik.yaml"
if [ -s "$server_traefik" ]; then
  targs="$(yq e -N 'select(.kind == "Deployment" and .metadata.name == "traefik") | .spec.template.spec.containers[] | select(.name == "traefik") | .args[]' "$server_traefik")"
  # one_arg <argument, its case as Traefik's docs write it>: Traefik gets it, once (it reads names in any case)
  one_arg() { [ "$(grep -icxF -- "$1" <<<"$targs")" = 1 ]; }
  server_domain="$(sed -n 's/^domain=//p' "$root/platform/server.sh")"
  assert "platform/server.sh names the domain (${server_domain:-none})" bash -c "[[ '$server_domain' =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+\$ ]]"
  assert "ovh/traefik: the Service opens NodePorts 80 and 443 and no other, and keeps each player's address (externalTrafficPolicy Local)" \
    test "$(yq e -N -o=json -I=0 'select(.kind == "Service")' "$server_traefik" | jq -c '.spec | [.type, .externalTrafficPolicy, ([.ports[] | [.port, .nodePort]] | sort)]')" = \
    '["NodePort","Local",[[80,80],[443,443]]]'
  assert "ovh/traefik: it trusts no forwarded header, so a player can't choose the address the game counts (ADR 0130)" \
    test -z "$(grep -iE 'forwardedheaders|proxyprotocol|notAppendXForwardedFor' <<<"$targs")"
  assert "ovh/traefik: HTTP only redirects, to HTTPS on 443" bash -c "$(declare -f one_arg); targs=\$1; one_arg '--entryPoints.web.http.redirections.entryPoint.to=:443' &&
    one_arg '--entryPoints.web.http.redirections.entryPoint.scheme=https' && one_arg '--entryPoints.web.http.redirections.entryPoint.permanent=true'" _ "$targs"
  assert "ovh/traefik: HTTPS with Let's Encrypt's certificate for $server_domain and no other name" bash -c "$(declare -f one_arg); targs=\$1; one_arg '--entryPoints.websecure.http.tls=true' &&
    one_arg '--entryPoints.websecure.http.tls.certResolver=letsencrypt' && one_arg '--entryPoints.websecure.http.tls.domains[0].main=$server_domain' &&
    [ \"\$(grep -ic 'tls.domains' <<<\"\$targs\")\" = 1 ] && ! grep -qi 'caServer' <<<\"\$targs\"" _ "$targs"
  # In the arguments, not the values: the chart leaves out a setting that is empty, and a resolver without a challenge
  # never asks for a certificate
  assert "ovh/traefik: Let's Encrypt checks the domain over 443 (the TLS-ALPN challenge), and no other way" bash -c "$(declare -f one_arg); targs=\$1; one_arg '--certificatesresolvers.letsencrypt.acme.tlschallenge.delay=15s' &&
    ! grep -qiE 'acme[.](httpchallenge|dnschallenge)' <<<\"\$targs\"" _ "$targs"
  assert "ovh/traefik: the certificate is on a volume Argo CD never deletes, and an update keeps the old pod until the new one is ready" bash -c "$(declare -f one_arg); targs=\$1; one_arg '--certificatesresolvers.letsencrypt.acme.storage=/data/acme.json' &&
    yq e -N 'select(.kind == \"PersistentVolumeClaim\") | .metadata.annotations[\"argocd.argoproj.io/sync-options\"]' '$server_traefik' | grep -qx 'Delete=false,Prune=false' &&
    [ \"\$(yq e -N 'select(.kind == \"Deployment\") | .spec | .strategy.type + \" \" + (.strategy.rollingUpdate.maxUnavailable | tostring) + \" \" + (.replicas | tostring) + \" \" + ([.template.spec.volumes[] | select(has(\"persistentVolumeClaim\")) | .persistentVolumeClaim.claimName] | join(\",\"))' '$server_traefik')\" = 'RollingUpdate 0 1 traefik' ]" _ "$targs"
  # HSTS as the ALB sends it (the chart's Ingress), and TLS 1.2 and up: its file provider's rules, and the entry point
  # that uses them. A middleware the entry point names and the file doesn't define closes every route.
  rules="$(yq e -N 'select(.kind == "ConfigMap" and .metadata.name == "traefik-file-provider") | .data["config.yml"]' "$server_traefik")"
  alb_hsts="$(sed -n 's/.*strict_transport_security[.]header_value=max-age=\([0-9]*\)$/\1/p' "$chart/templates/ingress.yaml")"
  assert "ovh/traefik: HSTS for as long as the ALB's (${alb_hsts:-none} s), and TLS 1.2 and up" bash -c "$(declare -f one_arg); targs=\$1; one_arg '--entryPoints.websecure.http.middlewares=hsts@file' &&
    [ \"\$(yq '[.http.middlewares.hsts.headers.stsSeconds, .tls.options.default.minVersion] | join(\" \")' <<<\"\$2\")\" = '$alb_hsts VersionTLS12' ]" _ "$targs" "$rules"
  # The node's side of it: k3s hands out NodePorts from 80 to 443 only, opens no other port for a load balancer, and
  # the fence lets in what Traefik opens, and SSH.
  assert "platform/server/k3s-config.yaml: NodePorts 80-443, no bundled Traefik and no service load balancer" \
    yq -e '."service-node-port-range" == "80-443" and ((.disable | sort | join(",")) == "servicelb,traefik")' "$server/k3s-config.yaml"
  # Every rule of it, in order: one more accept, or no drop at the end, and it's no fence
  assert "platform/server/edge.nft: the fence lets in TCP 22, 80 and 443, and drops every other new connection" \
    test "$(sed -n '/chain prerouting/,/^  }/p' "$server/edge.nft" | grep -vE '^ *(#|chain|})' | sed 's/^ *//' | paste -sd'|')" = \
    'type filter hook prerouting priority mangle; policy accept;|iifname { "lo", "cni0" } accept|ct state established,related accept|fib daddr . iif type local tcp dport { 22, 80, 443 } accept|udp sport 67 udp dport 68 accept|udp sport 547 udp dport 546 accept|meta l4proto { tcp, udp, sctp } counter drop'
  # Any other Service that asks for a port of the node's gets one from that range, past ufw, and the fence is all
  # that stops it: none may ask.
  asks=""
  for f in "$tmp"/addon_ovh_*.yaml "$tmp"/folder_ovh_*.yaml "$tmp"/ovh_*.yaml; do
    [ -e "$f" ] && [ "$f" != "$server_traefik" ] || continue
    if ! found="$(yq ea -N -o=json -I=0 'select(. != null)' "$f" | jq -r 'select(if .kind == "Service" then .spec.type == "NodePort" or .spec.type == "LoadBalancer" or ((.spec.externalIPs // []) | length > 0)
        else [.spec.template.spec?, .spec.jobTemplate.spec.template.spec? | values] | any(.hostNetwork == true or any((.containers + (.initContainers // []))[].ports[]?; has("hostPort"))) end)
      | .kind + "/" + .metadata.name')"; then found="unreadable: ${f##*/}"; fi
    asks+="${found:+$found }"
  done
  assert "ovh: nothing but Traefik opens a port on the node${asks:+ (does: $asks)}" test -z "$asks"
  # The API server's address inside the cluster is private, as Argo CD's and Postgres's NetworkPolicies expect, and
  # the unit adds the same one before k3s starts
  api_address="$(yq '."advertise-address"' "$server/k3s-config.yaml")"
  assert "platform/server: k3s's unit adds the API server's private address ($api_address)" \
    bash -c "[[ '$api_address' == 10.* ]] && grep -qx 'ExecStartPre=/sbin/ip address replace $api_address/32 dev lo' '$server/k3s.service'"
  assert "ovh/game: it admits the domain's page only (https://$server_domain)" \
    test "$(yq ea -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "ALLOWED_ORIGINS") | .value' "$tmp/ovh_game.yaml")" = "https://$server_domain"
  # k3s runs the Kubernetes minor every render here is checked against
  k3s_minor="$(sed -n 's/^k3s_version="v\(1[.][0-9]*\)[.].*/\1/p' "$server/node.sh")"
  assert "platform/server/node.sh: k3s runs Kubernetes $kube_minor, prod's version (found: ${k3s_minor:-none})" test "$k3s_minor" = "$kube_minor"
else
  bad "deploy/envs/ovh: Traefik didn't render, so the server's way in wasn't checked"
fi
# The alerts (ADR 0100): an environment with Prometheus has the rules too, and Alertmanager's config, the rules
# and their unit tests pass deploy/test/alerts.sh against that environment's render of kube-prometheus-stack.
for env in "${environments[@]}"; do
  has_prometheus "$env" || continue
  assert "$env: the alerts add-on deploys deploy/platform/alerts with Prometheus" \
    test "$(yq '.manifests + " " + .namespace' "$envs/$env/platform/alerts.yaml" 2>/dev/null)" = "deploy/platform/alerts monitoring"
  assert_shown "$env: the alerts and Alertmanager (deploy/test/alerts.sh)" bash "$here/alerts.sh" "$tmp/addon_${env}_kube-prometheus-stack.yaml"
done
# Each Grafana dashboard is valid JSON with a title and a uid: Argo CD sees only a ConfigMap, and a broken one
# just vanishes from Grafana, its sidecar's log the only trace (ADR 0055).
for f in "$root"/deploy/platform/dashboards/*.yaml; do
  [ -e "$f" ] || continue
  while IFS= read -r key; do
    assert "${f#"$root"/} $key: valid JSON with a title and a uid" \
      bash -c "yq '.data[\"$key\"]' '$f' | jq -e '.title and .uid' >/dev/null"
  done < <(yq '.data | keys | .[]' "$f")
  # Each game_ or validator_ metric its queries name is one that app registers, by its quoted name in the
  # one file where the app registers its metrics: a renamed metric leaves a panel empty, with no error
  # anywhere. A histogram's _bucket, _count and _sum series go by the histogram's name. The deploy check
  # runs on a change to either file (ci/checks.yaml); a metric registered anywhere else fails here.
  while IFS= read -r metric; do
    case "$metric" in
      game_*) src="$root/apps/game/src/metrics.ts" ;;
      *) src="$root/apps/validator/internal/server/server.go" ;;
    esac
    base="$(sed -E 's/_(bucket|count|sum)$//' <<<"$metric")"
    assert "${f#"$root"/}: $metric is a metric ${src#"$root"/} registers" \
      grep -qF -e "\"$metric\"" -e "\"$base\"" "$src"
  done < <(yq '.data[]' "$f" | jq -r '.. | .expr? // empty' | grep -oE '\b(game|validator)_[a-z0-9_]+' | sort -u)
done
# Kyverno's CEL can call out (http.Get, http.Post), read any resource (resource.Get), a global context entry
# (globalContext.Get) or an image's registry data (imagedata.Get): a policy that does could send what it sees
# out of the cluster. The golden path's policies only look at the object (ADR 0054). The check reads what
# Kyverno reads: every CEL expression (a key ending in "expression"), as YAML decodes it, so an escape such as
# \x68 is an h. It refuses any use of those names, called or not, since (http).Get, or a variable set to http,
# calls out just the same; a comment or a string that names one is refused too, and reworded.
policies="$root/platform/policies"
others="$(find "$policies" -mindepth 1 ! -name '*.yaml' -printf '%P\n')"
# Argo CD applies a folder's .yml, .json and .jsonnet files as well, which these checks wouldn't read.
assert "platform/policies: .yaml files only${others:+ (not: $(tr '\n' ' ' <<<"$others"))}" test -z "$others"
calls="" read_exprs=0
for f in "$policies"/*.yaml; do
  [ -e "$f" ] || continue
  if ! exprs="$(yq ea -N '.. | select(tag == "!!map") | to_entries[] | select(.key | test("(?i)expression$")) | .value | select(tag == "!!str")' "$f")"; then
    calls+="${f#"$root"/} (unreadable) "
    continue
  fi
  [ -n "$exprs" ] && read_exprs=$((read_exprs + 1))
  grep -qE "(^|[^A-Za-z0-9_.'\"])(http|resource|globalContext|imagedata)([^A-Za-z0-9_]|\$)" <<<"$exprs" && calls+="${f#"$root"/} "
done
assert "platform/policies: the call-out check read the expressions of every policy ($read_exprs files)" \
  test "$read_exprs" -gt 0 -a "$read_exprs" = "$(find "$policies" -maxdepth 1 -name '*.yaml' | wc -l)"
assert "platform/policies: no call out of the object (http, resource, globalContext, imagedata)${calls:+ (in: $calls)}" test -z "$calls"
# Deny and fail closed go together (ADR 0162). A ValidatingPolicy that denies has a webhook that fails closed, or a
# Kyverno outage would skip it quietly; one that only audits fails open, so an outage never stops anything for a rule
# that only reports. Each policy says which itself: Kyverno's default, Fail, would close the audits' webhooks too.
# A denying policy matches pods in the app namespace and nothing else, so while Kyverno is down no other namespace's
# pods wait for it: not Kyverno's own, not Argo CD's, not the operators'. It matches kubectl debug's way into a running
# pod too, pods/ephemeralcontainers (ADR 0165). The two image rules are the ones that deny.
# A ValidatingPolicy is alone in its file, so the checks below read every one: a second document would escape them.
vpols=0 mismatched="" denying="" wide="" loose="" shared=""
for f in "$policies"/*.yaml; do
  kinds="$(yq ea -N '.kind' "$f")"
  grep -qx ValidatingPolicy <<<"$kinds" || continue
  [ "$kinds" = ValidatingPolicy ] || shared+="$(basename "$f" .yaml) "
  vpols=$((vpols + 1))
  yq -e '((.spec.validationActions | join(",")) == "Deny" and .spec.failurePolicy == "Fail") or
    ((.spec.validationActions | join(",")) == "Audit" and .spec.failurePolicy == "Ignore")' "$f" >/dev/null 2>&1 ||
    mismatched+="$(basename "$f" .yaml) "
  [ "$(yq '.spec.validationActions | join(",")' "$f")" = Deny ] || continue
  denying+="$(basename "$f" .yaml) "
  yq -e '(.spec.matchConstraints.namespaceSelector | keys | join(",")) == "matchLabels" and
    (.spec.matchConstraints.namespaceSelector.matchLabels | to_entries | map(.key + "=" + .value) | join(",")) == "kubernetes.io/metadata.name=rarebit" and
    .spec.matchConstraints.objectSelector == null and
    ([.spec.matchConstraints.resourceRules[] | (.apiGroups | join(",")) + "/" + (.resources | sort | join(","))] | unique | join(" ")) == "/pods,pods/ephemeralcontainers"' \
    "$f" >/dev/null 2>&1 || wide+="$(basename "$f" .yaml) "
  # Nothing else in its spec: each of these would switch the rule off at admission, or narrow it, without changing
  # the lines above (evaluation.admission.enabled false, a matchCondition, an excludeResourceRules, matchPolicy).
  yq -e '(.spec | keys | sort | join(",")) == "evaluation,failurePolicy,matchConstraints,validationActions,validations,variables" and
    (.spec.evaluation | keys | join(",")) == "background" and (.spec.evaluation.background | keys | join(",")) == "enabled" and
    (.spec.matchConstraints | keys | sort | join(",")) == "namespaceSelector,resourceRules" and
    (.spec.matchConstraints.resourceRules | length) == 1 and
    (.spec.matchConstraints.resourceRules[0] | keys | sort | join(",")) == "apiGroups,apiVersions,operations,resources" and
    (.spec.matchConstraints.resourceRules[0].apiVersions | join(",")) == "v1" and
    (.spec.matchConstraints.resourceRules[0].apiGroups | length) == 1 and
    (.spec.matchConstraints.resourceRules[0].operations | sort | join(",")) == "CREATE,UPDATE"' \
    "$f" >/dev/null 2>&1 || loose+="$(basename "$f" .yaml) "
done
assert "platform/policies: each ValidatingPolicy is alone in its file${shared:+ (not: $shared)}" test -z "$shared"
assert "platform/policies: each ValidatingPolicy denies and fails closed, or audits and fails open ($vpols policies)${mismatched:+ (not: $mismatched)}" \
  test "$vpols" -gt 0 -a -z "$mismatched"
assert "platform/policies: a policy that denies has nothing in its spec that turns it off or narrows it at admission${loose:+ (not: $loose)}" \
  test -z "$loose"
assert "platform/policies: the policies that deny are require-image-digest and restrict-image-registries (${denying:-none})" \
  test "$denying" = "require-image-digest restrict-image-registries "
assert "platform/policies: a policy that denies matches pods, and their ephemeral containers, in the app namespace only${wide:+ (not: $wide)}" \
  test -z "$wide"
# The evidence for those two (ADR 0162): every image a pod in the app namespace would run, in each environment with
# the policies, passes both rules as the policies write them. That's each service as Argo CD renders it there (kind's
# own images as its bootstrap names them, from its local registry, deploy/kind/kind.sh), Postgres's image, and the
# CloudNativePG operator's, which every Postgres pod runs as an init container. The rules are read from the policies,
# not copied here: each is a list of i.matches('<regex>') and i.startsWith('<prefix>') terms joined by ||, and
# anything else fails this check until it learns to read it. A regex that uses RE2 beyond what bash's =~ reads the
# same way (a backslash before a letter, a (? group) fails it too.
# image_terms <policy file>: the rule's terms, one per line: "matches <regex>" or "startsWith <prefix>"
image_terms() {
  local expr terms rest t n out sep="" k
  [ "$(yq '.spec.validations | length' "$1")" = 1 ] || return 1
  [ "$(yq '.spec.variables[] | select(.name == "images") | .expression' "$1" | tr -s ' \n' ' ' | sed 's/ $//')" = \
    "object.spec.containers.map(c, c.image) + object.spec.?initContainers.orValue([]).map(c, c.image) + object.spec.?ephemeralContainers.orValue([]).map(c, c.image)" ] ||
    return 1
  expr="$(yq '.spec.validations[0].expression' "$1" | tr -d ' \n')"
  terms="$(grep -oE "i[.](matches|startsWith)[(]'[^'\\\\]*([\\\\][\\\\][^'\\\\]*)*'[)]" <<<"$expr")" || return 1
  n="$(grep -c . <<<"$terms")"
  rest="$expr"
  while IFS= read -r t; do rest="${rest/"$t"/}"; done <<<"$terms"
  for ((k = 1; k < n; k++)); do sep+="||"; done
  [ "$rest" = "variables.images.all(i,$sep)" ] || return 1
  # CEL's '\\' is one backslash
  out="$(sed -E "s/^i[.](matches|startsWith)[(]'(.*)'[)]\$/\1 \2/; s/[\\\\][\\\\]/\\\\/g" <<<"$terms")"
  ! grep -qE '[\\][A-Za-z]|[(][?]' <<<"$out" || return 1
  printf '%s\n' "$out"
}
# image_passes <image> <terms>: the image meets one of the terms, as CEL would read it
image_passes() {
  local how arg
  while read -r how arg; do
    case "$how" in
      matches) [[ $1 =~ $arg ]] && return 0 ;;
      startsWith) [[ $1 == "$arg"* ]] && return 0 ;;
    esac
  done <<<"$2"
  return 1
}
image_refused() { ! image_passes "$@"; }
# app_images <env>: every image a pod in the app namespace would run there, one per line
app_images() {
  local env=$1 svc
  for svc in "${services[@]}"; do
    if [ "$env" = kind ] && ours "$svc"; then
      render "$svc" kind --set global.registry=localhost:5001 --set-string "image.tag=local-0000000@sha256:$zeros"
    else
      cat "$tmp/${env}_${svc}.yaml"
    fi
  done | yq ea -N '.. | select(tag == "!!map" and has("containers")) | ((.containers // []) + (.initContainers // []))[] | .image'
  yq ea -N 'select(.kind == "Cluster") | .spec.imageName' "$tmp/folder_${env}_postgres.yaml"
  yq ea -N 'select(.kind == "Deployment") | .spec.template.spec.containers[].env[]? | select(.name == "OPERATOR_IMAGE_NAME") | .value' \
    "$tmp"/addon_"${env}"_*.yaml
}
enforced_envs=""
for env in "${environments[@]}"; do
  grep -lqx 'addon: policies' "$envs/$env"/platform/*.yaml 2>/dev/null && enforced_envs+="$env "
done
assert "the environments with the policies are kind, ovh and prod (${enforced_envs:-none})" test "$enforced_envs" = "kind ovh prod "
for pol in require-image-digest restrict-image-registries; do
  terms="$(image_terms "$policies/$pol.yaml")"
  assert "platform/policies/$pol.yaml: its rule is one list of i.matches and i.startsWith terms over every container's image" test -n "$terms"
  # The reading must refuse what the policy refuses, or every image would pass it
  assert "platform/policies/$pol.yaml: as read here, it refuses a tag-only image from Docker Hub" \
    image_refused 'docker.io/library/redis:8.10.3' "$terms"
  if [ "$pol" = restrict-image-registries ]; then
    assert "platform/policies/$pol.yaml: as read here, it accepts a main build of ours" image_passes "$our_registry/rarebit/game:$fake_tag" "$terms"
    for img in "$our_registry/rarebit/game:$fake_pr_tag" "ghcr.io/someone/rarebit/game:$fake_tag" "$our_registry/other/game:$fake_tag" \
      "$our_registry/rarebit/game:main-0000000"; do
      assert "platform/policies/$pol.yaml: as read here, it refuses $img" image_refused "$img" "$terms"
    done
  fi
  for env in $enforced_envs; do
    images="$(app_images "$env" | sort -u)"
    refused=""
    while IFS= read -r img; do
      [ -n "$img" ] || continue
      image_passes "$img" "$terms" || refused+="$img "
    done <<<"$images"
    assert "$env: every image a pod in the app namespace runs passes $pol ($(grep -c . <<<"$images") images)${refused:+ (not: $refused)}" \
      test -n "$terms" -a -z "$refused"
  done
done
# The list above is only as good as what app_images finds: each kind of image must be in it.
has_every_kind_of_image() {
  grep -qE '^(ghcr[.]io/levtovhaim/|localhost:5001/)rarebit/' <<<"$1" && grep -q redis <<<"$1" &&
    grep -q '^ghcr.io/cloudnative-pg/postgresql:' <<<"$1" && grep -q '^ghcr.io/cloudnative-pg/cloudnative-pg:' <<<"$1"
}
for env in $enforced_envs; do
  images="$(app_images "$env" | sort -u)"
  assert "$env: the app namespace's images include ours, Redis's, Postgres's and the CloudNativePG operator's" \
    has_every_kind_of_image "$images"
done
# The previews' fence (ADR 0086): refuses (Deny, and Fail when it can't decide), on preview namespaces, for what
# Argo CD's controller writes, and checks all four rules. A typo in any of these would switch it off quietly.
fence="$policies/preview-fence.yaml"
assert "platform/policies/preview-fence.yaml: Deny, failing closed, on namespaces labeled rarebit/preview" \
  yq ea -e '[select(.kind == "ValidatingAdmissionPolicyBinding") | ((.spec.policyName == "preview-fence") and ((.spec.validationActions | join(",")) == "Deny"))] +
    [select(.kind == "ValidatingAdmissionPolicy") | ((.metadata.name == "preview-fence") and (.spec.failurePolicy == "Fail") and
      (.spec.matchConstraints.namespaceSelector.matchExpressions[0].key == "rarebit/preview") and
      ((.spec.matchConstraints.resourceRules[0].operations | sort | join(",")) == "CREATE,UPDATE"))] | [length == 2, all] | all' "$fence"
# With sync impersonation on (ADR 0156), a sync's writes carry its project's account, not the controller's: the fence
# must name the two preview projects' accounts too, or it would stop checking previews without a word.
assert "platform/policies/preview-fence.yaml: what Argo CD writes, as its controller or as the two preview projects' accounts" \
  yq ea -e 'select(.kind == "ValidatingAdmissionPolicy") | [.spec.matchConditions[].expression] | any_c(. ==
    "request.userInfo.username in [\"system:serviceaccount:argocd:argocd-application-controller\", \"system:serviceaccount:argocd:argocd-sync-previews\", \"system:serviceaccount:argocd:argocd-sync-previews-base\"]")' "$fence"
# Namespaced objects only, twice over: Kubernetes ignores a namespace selector for cluster-scoped objects, so a rule
# without this matches every CRD and ClusterRole Argo CD writes, in any cluster, and refuses them, its own update
# included (seen on kind, 2026-12-01).
assert "platform/policies/preview-fence.yaml: namespaced objects only (scope Namespaced, and a request with a namespace)" \
  yq ea -e 'select(.kind == "ValidatingAdmissionPolicy") | (([.spec.matchConstraints.resourceRules[].scope] | unique | join(",")) == "Namespaced") and
    ([.spec.matchConditions[].expression] | any_c(. == "has(request.namespace) && request.namespace != \"\""))' "$fence"
assert "platform/policies/preview-fence.yaml: the preview's own Applications, ClusterIP, no cnpg.io/ label, PR images by digest" \
  test "$(yq ea 'select(.kind == "ValidatingAdmissionPolicy") | .spec.validations | length' "$fence")" = 4
# Its image rule, read from the policy: an upstream pattern, or our own with the namespace's own tag. Every image a
# preview runs passes it (fake_pr_tag is pull request 1's), and what it's there to refuse doesn't.
fence_rule="$(yq ea -N 'select(.kind == "ValidatingAdmissionPolicy") | .spec.validations[3].expression' "$fence" | tr -s ' \n' ' ' | sed 's/ $//')"
fence_shape='^variables[.]template == null [|][|] [(]variables[.]template[.]spec[.]containers [+] [(]has[(]variables[.]template[.]spec[.]initContainers[)] [?] variables[.]template[.]spec[.]initContainers : \[\][)][)] [.]all[(]c, c[.]image[.]matches[(]"([^"\\]+)"[)] [|][|] [(]c[.]image[.]matches[(]"([^"\\]+)"[)] && c[.]image[.]contains[(]":" [+] request[.]namespace [+] "-"[)][)][)]$'
upstream_re="" ours_re=""
if [[ $fence_rule =~ $fence_shape ]]; then upstream_re="${BASH_REMATCH[1]}" ours_re="${BASH_REMATCH[2]}"; fi
assert "platform/policies/preview-fence.yaml: its image rule reads as an upstream pattern, or ours with the preview's own tag" \
  test -n "$upstream_re" -a -n "$ours_re"
fenced() { # fenced <image> <namespace>: the rule accepts the image there
  [ -n "$ours_re" ] && { [[ $1 =~ $upstream_re ]] || { [[ $1 =~ $ours_re ]] && [[ $1 == *":$2-"* ]]; }; }
}
preview_images="$(for svc in "${services[@]}"; do [ "$svc" = canary ] || cat "$tmp/preview_$svc.yaml"; done |
  yq ea -N '.. | select(tag == "!!map" and has("containers")) | ((.containers // []) + (.initContainers // []))[] | .image' | sort -u)"
refused=""
while IFS= read -r img; do fenced "$img" pr-1 || refused+="${img:-(no image)} "; done <<<"$preview_images"
assert "platform/policies/preview-fence.yaml: every image a preview runs passes it ($(grep -c . <<<"$preview_images") images)${refused:+ (not: $refused)}" test -z "$refused"
not_fenced() { ! fenced "$@"; }
for img in "$our_registry/rarebit/game:pr-2-0000000@sha256:$zeros" "$our_registry/rarebit/game:pr-11-0000000@sha256:$zeros" \
  "$our_registry/rarebit/game:$fake_tag" "$our_registry/rarebit/game:pr-1-0000000" "ghcr.io/someone/rarebit/game:$fake_pr_tag" \
  "$our_registry/other/game:$fake_pr_tag" "docker.io/library/redis:8@sha256:$zeros"; do
  assert "platform/policies/preview-fence.yaml: in pr-1 it refuses $img" not_fenced "$img" pr-1
done
# KEDA's operator's fence (ADR 0105): refuses (Deny, and Fail when it can't decide) every create, update and delete of
# an APIService, a webhook configuration or a Job by the operator, but an update of its own two's CA. The account it
# matches is checked against KEDA's render above.
kfence="$policies/keda-operator-fence.yaml"
assert "platform/policies/keda-operator-fence.yaml: Deny, failing closed" \
  yq ea -e '[select(.kind == "ValidatingAdmissionPolicyBinding") | ((.spec.policyName == "keda-operator-fence") and ((.spec.validationActions | join(",")) == "Deny"))] +
    [select(.kind == "ValidatingAdmissionPolicy") | ((.metadata.name == "keda-operator-fence") and (.spec.failurePolicy == "Fail"))] | [length == 2, all] | all' "$kfence"
kfence_rules="$(yq ea -N 'select(.kind == "ValidatingAdmissionPolicy") | .spec.matchConstraints.resourceRules[] |
  (.apiGroups | join(",")) + " " + (.resources | join(",")) + " " + (.operations | sort | join(",")) + " " + (.scope // "*")' "$kfence")"
assert "platform/policies/keda-operator-fence.yaml: create, update and delete of APIServices, webhook configurations, Jobs and CronJobs, whatever their version (${kfence_rules//$'\n'/; })" \
  test "$kfence_rules" = "apiregistration.k8s.io apiservices,apiservices/* CREATE,DELETE,UPDATE *
admissionregistration.k8s.io validatingwebhookconfigurations,mutatingwebhookconfigurations CREATE,DELETE,UPDATE *
batch jobs,jobs/*,cronjobs,cronjobs/* CREATE,DELETE,UPDATE *"
assert "platform/policies/keda-operator-fence.yaml: every version of each group" \
  yq ea -e 'select(.kind == "ValidatingAdmissionPolicy") | [.spec.matchConstraints.resourceRules[].apiVersions | join(",")] | all_c(. == "*")' "$kfence"
assert "platform/policies/keda-operator-fence.yaml: no namespace or object selector (it fences cluster-wide objects)" \
  yq ea -e 'select(.kind == "ValidatingAdmissionPolicy") | (.spec.matchConstraints.namespaceSelector == null) and (.spec.matchConstraints.objectSelector == null)' "$kfence"
assert "platform/policies/keda-operator-fence.yaml: no Jobs, own objects only, metadata, the APIService's spec, the webhooks" \
  test "$(yq ea 'select(.kind == "ValidatingAdmissionPolicy") | .spec.validations | length' "$kfence")" = 5
# No binding to cluster-admin (ADR 0157): every ClusterRoleBinding and RoleBinding, in any namespace, created or
# updated, whose role is the cluster-admin ClusterRole, and only the platform's own three, each with its exact
# subjects. A narrower match, another allowed binding or a looser subject check would let one through quietly.
cpol="$policies/restrict-cluster-admin-bindings.yaml"
cpol_rules="$(yq -N '.spec.matchConstraints.resourceRules[] | (.apiGroups | join(",")) + " " + (.apiVersions | join(",")) + " " +
  (.resources | sort | join(",")) + " " + (.operations | sort | join(","))' "$cpol")"
assert "platform/policies/restrict-cluster-admin-bindings.yaml: create and update of every ClusterRoleBinding and RoleBinding (${cpol_rules//$'\n'/; })" \
  test "$cpol_rules" = "rbac.authorization.k8s.io v1 clusterrolebindings,rolebindings CREATE,UPDATE"
assert "platform/policies/restrict-cluster-admin-bindings.yaml: no namespace or object selector, checked in the background too" \
  yq -e '.kind == "ValidatingPolicy" and .spec.matchConstraints.namespaceSelector == null and .spec.matchConstraints.objectSelector == null and
    .spec.evaluation.background.enabled == true' "$cpol"
assert "platform/policies/restrict-cluster-admin-bindings.yaml: it matches every binding to the cluster-admin ClusterRole, and no other" \
  yq -e '(.spec.matchConditions | length) == 1 and .spec.matchConditions[0].expression == "object.roleRef.kind == \"ClusterRole\" && object.roleRef.name == \"cluster-admin\""' "$cpol"
cpol_allowed="$(yq '.spec.variables[] | select(.name == "allowed") | .expression' "$cpol" | grep -oE 'object[.]metadata[.]name == "[^"]+" && variables[.]subjects == \[[^]]*\]' | sort | tr '\n' ';')"
assert "platform/policies/restrict-cluster-admin-bindings.yaml: only the platform's three bindings, each with its exact subjects (${cpol_allowed:-none})" \
  test "$cpol_allowed" = 'object.metadata.name == "cluster-admin" && variables.subjects == ["Group:system:masters"];object.metadata.name == "eks:addon-cluster-admin" && variables.subjects == ["User:eks:addon-manager"];object.metadata.name == "kubeadm:cluster-admins" && variables.subjects == ["Group:kubeadm:cluster-admins"];'
# shellcheck disable=SC2016 # yq's own variable
assert "platform/policies/restrict-cluster-admin-bindings.yaml: three allowed bindings in all, ClusterRoleBindings only, and one rule that is the list" \
  yq -e '(.spec.variables[] | select(.name == "allowed") | .expression) as $e | (
    ($e | test("^object[.]kind == \"ClusterRoleBinding\" && [(]")) and
    ([$e | match("object[.]metadata[.]name"; "g")] | length) == 3 and
    (.spec.validations | length) == 1 and .spec.validations[0].expression == "variables.allowed" and
    ((.spec.validationActions | join(",")) == "Audit" or (.spec.validationActions | join(",")) == "Deny"))' "$cpol"

# Argo CD's own chart and manifests (deploy/argocd, ADR 0051). Each bootstrap (kind's, infra/modules/gitops) installs the
# chart deploy/argocd/chart.yaml pins, and applies root.yaml; Argo CD syncs deploy/argocd/apps after that.
#   - The chart, like an add-on's: every image by digest, everything in argocd.
#   - The manifests against the schemas of Argo CD's CRDs in that chart, made strict (deploy/test/schemas/README.md).
#     They're taken from the chart on each run: ApplicationSet's alone is 2 MB.
#   - The guards a typo would drop silently (ADRs 0051, 0058): what an ApplicationSet deletes, missingkey=error, the
#     reads of the cluster's branch and environment that fail when it has none, the text Argo CD parses after
#     filling it in, and a root that deploys nothing but projects and sets.
argocd_version="$(yq '.version' "$root/deploy/argocd/chart.yaml")"
argocd_repo="$(yq '.repository' "$root/deploy/argocd/chart.yaml")"
assert "deploy/argocd/chart.yaml: the argo-cd chart, which every bootstrap installs" test "$(yq '.name' "$root/deploy/argocd/chart.yaml")" = argo-cd
argocd_out="$tmp/argocd.yaml"
if [[ $argocd_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -n $argocd_repo ]] &&
  helm_fetch "$argocd_out" argocd argo-cd "$argocd_repo" "$argocd_version" argocd "$root/deploy/argocd/values.yaml"; then
  pass=$((pass + 1))
  unpinned="$(unpinned_images "$argocd_out")"
  assert "argo-cd $argocd_version: every image pinned by digest${unpinned:+ (not: $(tr '\n' ' ' <<<"$unpinned"))}" test -z "$unpinned"
  outside="$(yq ea -N '.metadata.namespace | select(. != null)' "$argocd_out" | sort -u | grep -vx argocd)"
  assert "argo-cd $argocd_version: everything in argocd${outside:+ (in: $(tr '\n' ' ' <<<"$outside"))}" test -z "$outside"
  # Argo CD's cache runs the game's Redis image, from ECR Public, and loads none of its modules either (ADR 0153)
  argo_redis='select(.kind == "Deployment" and .metadata.name == "argocd-redis") | .spec.template.spec'
  assert "argo-cd $argocd_version: its Redis is the official image from ECR Public, not Docker Hub (ADR 0153)" \
    test "$(yq ea "$argo_redis | .containers[] | select(.name == \"redis\") | .image" "$argocd_out" | grep -cE '^public[.]ecr[.]aws/docker/library/redis:')" = 1
  assert "argo-cd $argocd_version: its Redis loads none of its image's modules" \
    test "$(yq ea "$argo_redis | $(no_redis_modules '.containers[] | select(.name == "redis")')" "$argocd_out")" = true
  mkdir -p "$tmp/schemas/argoproj.io"
  for kind in Application ApplicationSet AppProject; do
    yq ea -N -o=json "select(.kind == \"CustomResourceDefinition\" and .spec.names.kind == \"$kind\") | .spec.versions[] | select(.name == \"v1alpha1\") | .schema.openAPIV3Schema" "$argocd_out" |
      jq 'walk(if type == "object" and has("properties") and (has("additionalProperties") | not)
          and ((.["x-kubernetes-preserve-unknown-fields"] // false) | not)
        then . + {additionalProperties: false} else . end)' >"$tmp/schemas/argoproj.io/${kind,,}_v1alpha1.json"
  done
  assert_shown "deploy/argocd: root.yaml and apps/ pass kubeconform, with Argo CD's own schemas" \
    kconform -strict -summary -cache "${KUBECONFORM_CACHE:-$tmp}" -schema-location default \
    -schema-location "$tmp/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    "$root/deploy/argocd/root.yaml" "$root"/deploy/argocd/apps/*.yaml
  # Argo CD's network (ADR 0160): its own policies, both ways, from extraObjects in deploy/argocd/values.yaml. Each
  # one as a line: name, types, the pods it selects (app.kubernetes.io/name, "ALL" for every pod, "?" for a selector
  # it can't read), then each rule's peers and ports. The list is the policy: a rule added, widened or dropped fails.
  # shellcheck disable=SC2016 # jq's own variables
  argocd_np='def names: if (. // {}) == {} then "ALL"
      elif has("matchExpressions") then ([.matchExpressions[] | select(.key == "app.kubernetes.io/name" and .operator == "In") | .values[]] | sort | join("+")) +
        (if ((.matchExpressions | length) != 1) or has("matchLabels") then "?" else "" end)
      else (.matchLabels["app.kubernetes.io/name"] // "?") + (if (.matchLabels | length) != 1 then "?" else "" end) end;
    def peer: if has("ipBlock") then .ipBlock.cidr + (if .ipBlock.except then " except " + (.ipBlock.except | sort | join(",")) else "" end)
      elif has("namespaceSelector") then (.namespaceSelector.matchLabels["kubernetes.io/metadata.name"] // "?") + "/" +
        ((.podSelector.matchLabels // {}) | to_entries | map(.key + "=" + .value) | join(","))
      else (.podSelector | names) end;
    def peers($p): if (($p // []) | length) == 0 then "ANY" else ($p | map(peer) | join(" | ")) end;
    def ports: if ((. // []) | length) == 0 then "all" else (map((.protocol // "TCP") + "/" + (.port | tostring)) | sort | join(",")) end;
    ([.metadata.name + " [" + (.spec.policyTypes | sort | join(",")) + "] " + (.spec.podSelector | names)] +
      [.spec.ingress[]? | "in from " + peers(.from) + " @ " + (.ports | ports)] +
      [.spec.egress[]? | "out to " + peers(.to) + " @ " + (.ports | ports)]) | join("; ")'
  argocd_nps="$(yq ea -N -o=json -I=0 'select(.kind == "NetworkPolicy")' "$argocd_out" | jq -r "$argocd_np" | LC_ALL=C sort)"
  assert_shown "argo-cd $argocd_version: Argo CD's NetworkPolicies are exactly ADR 0160's" diff <(cat <<'POLICIES'
argocd-deny-all [Egress,Ingress] ALL
argocd-dns [Egress] ALL; out to kube-system/k8s-app=kube-dns @ TCP/53,UDP/53
argocd-kubernetes-api [Egress] argocd-application-controller+argocd-applicationset-controller+argocd-notifications-controller+argocd-redis-secret-init+argocd-server; out to 10.0.0.0/8 | 172.16.0.0/12 | 192.168.0.0/16 @ TCP/443,TCP/6443
argocd-public-https [Egress] argocd-applicationset-controller+argocd-notifications-controller+argocd-repo-server; out to 0.0.0.0/0 except 10.0.0.0/8,100.64.0.0/10,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16 @ TCP/443
argocd-redis [Ingress] argocd-redis; in from argocd-application-controller+argocd-repo-server+argocd-server @ TCP/6379
argocd-redis-clients [Egress] argocd-application-controller+argocd-repo-server+argocd-server; out to argocd-redis @ TCP/6379
argocd-repo-server [Ingress] argocd-repo-server; in from argocd-application-controller+argocd-applicationset-controller+argocd-notifications-controller+argocd-server @ TCP/8081
argocd-repo-server-clients [Egress] argocd-application-controller+argocd-applicationset-controller+argocd-notifications-controller+argocd-server; out to argocd-repo-server @ TCP/8081
POLICIES
  ) <(printf '%s\n' "$argocd_nps")
  # The UI and API server takes no connection from inside the cluster: a policy that selects it (or every pod) has no
  # ingress rule. kubectl port-forward doesn't pass through NetworkPolicy, so it stays the way in.
  to_server="$(grep -E '^[^ ]+ \[[^]]*\] ([^;]*[+ ])?(argocd-server|ALL)(\+[^;]*)?;.*in from' <<<"$argocd_nps" | cut -d' ' -f1 | paste -sd, -)"
  assert "argo-cd $argocd_version: no policy lets anything in the cluster reach the UI and API server${to_server:+ (does: $to_server)}" test -z "$to_server"
  # Every name a policy selects or admits is a pod the chart renders: after a chart upgrade renames one, its rule
  # would match nothing, and the component would lose its traffic or keep a peer it shouldn't.
  argocd_pods="$(yq ea -N 'select(.kind == "Deployment" or .kind == "StatefulSet" or .kind == "Job") | .spec.template.metadata.labels["app.kubernetes.io/name"]' "$argocd_out" | sort -u)"
  argocd_named="$(grep -oE 'argocd-[a-z-]+' <<<"$(cut -d' ' -f3- <<<"$argocd_nps")" | sort -u)"
  unknown="$(comm -13 <(printf '%s\n' "$argocd_pods") <(printf '%s\n' "$argocd_named") | paste -sd, -)"
  assert "argo-cd $argocd_version: every component the policies name is a pod the chart renders${unknown:+ (not: $unknown)}" test -z "$unknown"
  unnamed="$(comm -23 <(printf '%s\n' "$argocd_pods") <(printf '%s\n' "$argocd_named") | paste -sd, -)"
  assert "argo-cd $argocd_version: every pod the chart renders is named by a policy${unnamed:+ (not: $unnamed)}" test -z "$unnamed"
else
  bad "argo-cd ${argocd_version:-(no version in deploy/argocd/chart.yaml)} from ${argocd_repo:-(no repository in deploy/argocd/chart.yaml)} renders: $(grep -m1 -v '^$' "$argocd_out.err" 2>/dev/null)"
fi
apps_dir="$root/deploy/argocd/apps"
# The root applies every .yml, .json and .jsonnet file in the folder too, which these checks wouldn't read.
others="$(find "$apps_dir" -mindepth 1 ! -name '*.yaml' -printf '%P\n')"
assert "deploy/argocd/apps: .yaml files only${others:+ (not: $(tr '\n' ' ' <<<"$others"))}" test -z "$others"
# all_sets <file> <condition>: true when the file has an ApplicationSet and every one meets the condition
# (yq applies "and" and "all" to the wrong input here, so both tests run on the list, then all of them)
all_sets() { yq ea -e "[select(.kind == \"ApplicationSet\") | $2] | [length > 0, all] | all" "$1"; }
# count <fixed text> <file>: how many times the text appears, however many on one line
count() { grep -oF -- "$1" "$2" | wc -l; }
appsets=0
for f in "$apps_dir"/*.yaml; do
  [ "$(yq ea '[select(.kind == "ApplicationSet")] | length' "$f")" = 0 ] && continue
  appsets=$((appsets + 1))
  id="deploy/argocd/apps/$(basename "$f")"
  if [ "$(basename "$f")" = previews.yaml ]; then
    # A preview's Applications take what they deployed with them: its namespace, data and all (ADR 0081).
    assert "$id: a preview that ends is deleted with its namespace (preserveResourcesOnDeletion false)" \
      all_sets "$f" '.spec.syncPolicy.preserveResourcesOnDeletion == false'
  else
    assert "$id: an Application it stops generating leaves what it deployed (preserveResourcesOnDeletion)" \
      all_sets "$f" '.spec.syncPolicy.preserveResourcesOnDeletion == true'
  fi
  # The controller adds its resources finalizer only to a template that names none of its own.
  assert "$id: its Applications get no finalizer from the template" \
    all_sets "$f" '(.spec.template.metadata | has("finalizers") | not) and ((.spec.templatePatch // "") | test("finalizers") | not)'
  assert "$id: a field its template misses fails the render (missingkey=error)" \
    all_sets "$f" '.spec.goTemplate == true and (.spec.goTemplateOptions // [] | any_c(. == "missingkey=error"))'
  assert "$id: a retried sync takes the latest commit (retry.refresh)" all_sets "$f" '.spec.template.spec.syncPolicy.retry.refresh == true'
  for read in 'annotations "rarebit/revision"' 'labels "rarebit/env"' 'annotations "rarebit/registry"' \
    'annotations "rarebit/preview-origin"' 'annotations "rarebit/preview-registry"' 'annotations "rarebit/preview-ingress-class"'; do
    reads="$(count "${read#* }" "$f")"
    guarded="$(count "or (index .metadata.$read) (fail " "$f")"
    # Every set reads the branch, and all but the previews' the environment; the other settings only some
    # sets read: nothing to guard where there's no read.
    case "${read#* }" in
      '"rarebit/revision"') ;;
      '"rarebit/env"') [ "$reads" = 0 ] && [ "$(basename "$f")" = previews.yaml ] && continue ;;
      *) [ "$reads" = 0 ] && continue ;;
    esac
    assert "$id: every read of the cluster's ${read#* } fails when it has none ($guarded of $reads)" test "$reads" -gt 0 -a "$guarded" = "$reads"
  done
  assert "$id: no key built in a raw string, out of the guards' sight" test "$(count '`rarebit/' "$f")" = 0
  # Text Argo CD parses as YAML after filling it in decodes with unknown fields dropped, not refused: a misspelled
  # key would vanish without an error. Only the keys the template is known to need.
  keys() { grep -oE '^[[:space:]]*(- )?[A-Za-z][A-Za-z0-9]*:' | sed -E 's/^[[:space:]]*(- )?//; s/:$//' | sort -u; }
  extra="$(yq ea -N 'select(.kind == "ApplicationSet") | .spec.templatePatch // ""' "$f" | keys |
    grep -vxE 'spec|sources|repoURL|chart|targetRevision|helm|releaseName|valueFiles|ref|path|values|valuesObject|ignoreDifferences')"
  assert "$id: its templatePatch holds only the keys it's known to need${extra:+ (not: $(tr '\n' ' ' <<<"$extra"))}" test -z "$extra"
  extra="$(yq ea -N 'select(.kind == "ApplicationSet") | .spec.template.spec.sources[]?.helm.values // ""' "$f" | keys |
    grep -vxE 'global|image|registry|domain|tag')"
  assert "$id: its Helm values text holds only global.registry, global.domain and image.tag${extra:+ (not: $(tr '\n' ' ' <<<"$extra"))}" test -z "$extra"
done
assert "deploy/argocd/apps: the platform, services and previews ApplicationSets were checked ($appsets)" test "$appsets" -ge 3
assert "deploy/argocd/root.yaml: the root project deploys only AppProjects and ApplicationSets, into argocd here" \
  yq ea -e 'select(.kind == "AppProject" and .metadata.name == "root") | (.spec.clusterResourceWhitelist | length == 0) and
    (([.spec.namespaceResourceWhitelist[] | .group + "/" + .kind] | sort | join(",")) == "argoproj.io/AppProject,argoproj.io/ApplicationSet") and
    (([.spec.destinations[] | .server + " " + .namespace] | join(",")) == "https://kubernetes.default.svc argocd")' "$root/deploy/argocd/root.yaml"
assert "deploy/argocd/root.yaml: the root Application is in that project, and syncs deploy/argocd/apps only" \
  yq ea -e 'select(.kind == "Application" and .metadata.name == "root") | .spec.project == "root" and .spec.source.path == "deploy/argocd/apps"
    and .spec.syncPolicy.retry.refresh == true' "$root/deploy/argocd/root.yaml"
# The root project lets the root sync AppProjects, so one named root under apps/ would replace it.
assert "deploy/argocd/apps: no AppProject named root" test "$(yq ea '[select(.kind == "AppProject" and .metadata.name == "root")] | length' "$apps_dir"/*.yaml)" = 0
# Previews (ADRs 0080 to 0082): the two sets, their projects and the base chart. What a pull request controls
# (its commit, its chart, its images) never reaches the base, and the base fences in what it does.
previews_file="$apps_dir/previews.yaml"
assert "previews.yaml: two ApplicationSets, previews-base and previews" \
  test "$(yq ea -N 'select(.kind == "ApplicationSet") | .metadata.name' "$previews_file" | sort | tr '\n' ' ')" = "previews previews-base "
assert "previews.yaml: both sets make the same previews (the same generators)" \
  test "$(yq ea -o=json -I0 'select(.metadata.name == "previews-base") | .spec.generators' "$previews_file")" = \
  "$(yq ea -o=json -I0 'select(.metadata.name == "previews") | .spec.generators' "$previews_file")"
# (In yq, | binds tighter than and: each condition after a pipe is in parentheses. And yq compares strings, not
# lists or maps, so lists are joined first.)
# shellcheck disable=SC2016 # yq's own $g, not a shell expansion
assert "previews.yaml: clusters labeled for previews, open pull requests labeled preview, and CI's file for each" \
  all_sets "$previews_file" '(.spec.generators[0].matrix.generators as $g |
    (($g[0].clusters.selector.matchLabels["rarebit/previews"] == "enabled") and
    (($g[1].matrix.generators[0].pullRequest.github.labels | join(",")) == "preview") and
    ($g[1].matrix.generators[1].git.revision == "previews") and
    ($g[1].matrix.generators[1].git.files[0].path == "pr-{{ \"{{\" }} .number {{ \"}}\" }}.yaml")))'
assert "previews.yaml: the base is deploy/preview from the cluster's own branch, in project previews-base" \
  yq ea -e '[select(.metadata.name == "previews-base") | .spec.template.spec | ((.project == "previews-base") and
    (.source.path == "deploy/preview") and (.source.targetRevision | test("rarebit/revision")))] | [length == 1, all] | all' "$previews_file"
assert "previews.yaml: the services are in project previews, each in namespace pr-<number>" \
  all_sets "$previews_file" '.spec.template.spec.destination.namespace == "pr-{{ .number }}"'
assert "previews.yaml: the services' set uses project previews" \
  yq ea -e '[select(.metadata.name == "previews") | .spec.template.spec.project == "previews"] | [length == 1, all] | all' "$previews_file"
# shellcheck disable=SC2016 # the template's own $svc, matched literally
listed="$(yq ea 'select(.metadata.name == "previews") | .spec.templatePatch' "$previews_file" |
  grep -oE 'range \$svc := list( "[a-z0-9-]+")+' | grep -oE '"[a-z0-9-]+"' | tr -d '"' | sort | tr '\n' ' ')"
# All but the canary (ADR 0140): a preview's games are its pull request's checks and the arena's, and its alerts page
# nobody, so a canary there would only take a pod of its quota.
assert "previews.yaml: a preview runs every service in deploy/apps but the canary (${listed:-none})" \
  test "$listed" = "$(printf '%s\n' "${services[@]}" | grep -vx canary | sort | tr '\n' ' ')"
# The services' templatePatch, filled in by Helm's template engine (Go's text/template and sprig, as Argo CD's
# goTemplate) for a preview state, as "<service> <image tag>" for each source, in the template's order. A pull
# request older than a service (its state names no image for it) gets a preview without that service, whose values
# files its commit doesn't have, rather than one that fails whole; an image that fails the checks still shows as
# invalid (ADRs 0082, 0168).
preview_services() { # <state file>
  local chart="$tmp/patch-chart"
  mkdir -p "$chart/templates"
  printf 'apiVersion: v2\nname: patch\nversion: 0.0.0\n' >"$chart/Chart.yaml"
  { echo '{{- define "patch" }}'; yq ea 'select(.metadata.name == "previews") | .spec.templatePatch' "$previews_file"
    echo '{{- end }}'; } >"$chart/templates/_patch.tpl"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: patch}\ndata:\n  patch: |\n%s\n' \
    '{{ include "patch" (.Values | toYaml | fromYaml) | indent 4 }}' >"$chart/templates/out.yaml"
  helm template patch "$chart" -f "$1" | yq '.data.patch' |
    yq '.spec.sources[] | select(.helm) | .helm.releaseName + " " + (.helm.valuesObject.image.tag // "-")' | paste -sd, -
}
# shellcheck disable=SC2016 # the template's own $svc, matched literally
in_order="$(yq ea 'select(.metadata.name == "previews") | .spec.templatePatch' "$previews_file" |
  grep -oE 'range \$svc := list( "[a-z0-9-]+")+' | grep -oE '"[a-z0-9-]+"' | tr -d '"')"
ok_tag="pr-7-0123456@sha256:$(printf '%064d' 0)"
preview_state() { # <state file> <ingest's image tag, or "" for none>
  local svc
  { echo 'number: 7'
    echo 'metadata: {annotations: {rarebit/preview-registry: reg.example, rarebit/preview-origin: "https://*.example"}}'
    echo 'preview:'
    echo '  sha: "0123456789abcdef0123456789abcdef01234567"'
    echo '  images:'
    for svc in $(printf '%s\n' "$in_order" | grep -vx redis | grep -vx ingest | sed 's/-migrate$//' | sort -u); do
      echo "    $svc: \"$ok_tag\""
    done
    [ -z "$2" ] || echo "    ingest: \"$2\""; } >"$1"
}
expected() { # <ingest's line, or "" for none>: every listed service by its digest, redis by the chart's tag
  local svc line
  for svc in $in_order; do
    case "$svc" in
      redis) line="redis -" ;;
      ingest) [ -n "$1" ] || continue; line="$1" ;;
      *) line="$svc $ok_tag" ;;
    esac
    echo "$line"
  done | paste -sd, -
}
preview_state "$tmp/state-all.yaml" "$ok_tag"
preview_state "$tmp/state-older.yaml" ""
preview_state "$tmp/state-bad.yaml" latest
assert "previews.yaml: a preview whose state names every image runs every listed service, each by its digest" \
  test "$(preview_services "$tmp/state-all.yaml")" = "$(expected "ingest $ok_tag")"
assert "previews.yaml: a pull request older than ingest (no image for it in its state) gets its preview without ingest" \
  test "$(preview_services "$tmp/state-older.yaml")" = "$(expected "")"
assert "previews.yaml: an image that fails the checks still shows as invalid" \
  test "$(preview_services "$tmp/state-bad.yaml")" = "$(expected "ingest invalid")"
assert "projects.yaml: previews takes the shared chart's workloads only, nothing cluster-wide, into pr-* only" \
  yq ea -e 'select(.kind == "AppProject" and .metadata.name == "previews") | ((.spec.clusterResourceWhitelist | length == 0) and
    (([.spec.namespaceResourceWhitelist[] | .group + "/" + .kind] | sort | join(",")) == "/Service,/ServiceAccount,apps/Deployment,batch/Job,policy/PodDisruptionBudget") and
    (([.spec.destinations[].namespace] | unique | join(",")) == "pr-*"))' "$projects"
assert "projects.yaml: previews-base takes the namespace and its guardrails, into pr-* only" \
  yq ea -e 'select(.kind == "AppProject" and .metadata.name == "previews-base") |
    ((([.spec.clusterResourceWhitelist[] | .group + "/" + .kind] | join(",")) == "/Namespace") and
    (([.spec.destinations[].namespace] | unique | join(",")) == "pr-*"))' "$projects"
# The base chart (deploy/preview), with the values the base set passes for pull request 12 on kind
preview_chart="$root/deploy/preview"
preview_render() { # preview_render [namespace] [helm args...]
  local ns=${1:-pr-12}
  shift || true
  helm template preview "$preview_chart" --kube-version "$kube_version" -n "$ns" --set-string number=12 \
    --set-string origin=http://pr-12.preview.localhost:8090 "$@"
}
assert "deploy/preview: helm lint --strict" helm lint --strict "$preview_chart" --set-string number=12 --set-string origin=http://pr-12.preview.localhost:8090
preview_out="$tmp/preview-base.yaml"
if preview_render >"$preview_out" 2>"$preview_out.err"; then
  pass=$((pass + 1))
  pq() { yq ea -e "$1" "$preview_out" >/dev/null 2>&1; }
  assert "deploy/preview passes kubeconform" kconform -strict -summary -cache "${KUBECONFORM_CACHE:-$tmp}" -schema-location default \
    -skip postgresql.cnpg.io/v1/Cluster "$preview_out"
  assert "deploy/preview: namespace pr-12, restricted Pod Security enforced" \
    pq 'select(.kind == "Namespace") | ((.metadata.name == "pr-12") and (.metadata.labels["pod-security.kubernetes.io/enforce"] == "restricted"))'
  assert "deploy/preview: the quota allows no load balancer and no node port" \
    pq 'select(.kind == "ResourceQuota") | ((.spec.hard["services.loadbalancers"] == "0") and (.spec.hard["services.nodeports"] == "0"))'
  assert "deploy/preview: a default-deny network policy, both ways, for every pod" \
    pq '[select(.kind == "NetworkPolicy") | select(((.spec.podSelector | length) == 0) and ((.spec.policyTypes | sort | join(",")) == "Egress,Ingress") and
      (.spec | has("ingress") | not) and (.spec | has("egress") | not))] | length == 1'
  assert "deploy/preview: DNS egress to kube-dns, on 53 over UDP and TCP" \
    pq '[select(.kind == "NetworkPolicy") | .spec.egress[]? | select(.to[]?.podSelector.matchLabels["k8s-app"] == "kube-dns") |
      .ports | map(.protocol + "/" + (.port | tostring)) | sort | join(",")] | any_c(. == "TCP/53,UDP/53")'
  # Egress with no "to" goes anywhere: only Postgres's, to the Kubernetes API's ports.
  assert "deploy/preview: no egress outside the namespace beyond DNS and Postgres's API access" \
    pq '[select(.kind == "NetworkPolicy") | .spec.egress[]? | select(has("to") | not) | (.ports // []) | map(.port | tostring) | sort | join(",")] |
      ((length == 1) and all_c(. == "443,6443"))'
  # On Traefik (kind), the route lives in preview-routes, the one namespace Traefik serves for previews (ADR 0166),
  # with two ExternalName Services there as its backends, each naming the preview's own Service: nothing else of
  # the base leaves pr-12.
  assert "deploy/preview: one Ingress, in preview-routes, on the preview's own host: /socket.io to the game, the rest to the web UI" \
    pq '[select(.kind == "Ingress")] | ((length == 1) and (.[0].metadata.namespace == "preview-routes") and (.[0].metadata.name == "pr-12") and
      (.[0].spec.ingressClassName == "traefik") and (.[0].spec.rules | length == 1) and (.[0].spec.rules[0].host == "pr-12.preview.localhost") and
      ((.[0].spec.rules[0].http.paths | map(.path + "=" + .backend.service.name + ":" + .backend.service.port.name) | join(",")) ==
        "/socket.io=pr-12-game:http,/=pr-12-web:http"))'
  game_port="$(yq '.port' "$apps/game/values.yaml")" web_port="$(yq '.port' "$apps/web/values.yaml")"
  routes="$(yq e -N 'select(.kind == "Service") | .metadata.namespace + "/" + .metadata.name + " " + .spec.type + " " + .spec.externalName + " " +
    (.spec.ports | map(.name + "=" + (.port | tostring)) | join(","))' "$preview_out" | sort | paste -sd';' -)"
  assert "deploy/preview: its route's backends are the preview's game and web, by name, on their ports (${routes:-none})" \
    test "$routes" = "preview-routes/pr-12-game ExternalName game.pr-12.svc.cluster.local http=$game_port;preview-routes/pr-12-web ExternalName web.pr-12.svc.cluster.local http=$web_port"
  outside="$(yq e -N 'select(.metadata.namespace != null and .metadata.namespace != "pr-12") | .kind + "/" + .metadata.namespace + "/" + .metadata.name' "$preview_out" | sort | paste -sd, -)"
  assert "deploy/preview: outside pr-12, only the route and its two Services, in preview-routes (${outside:-none})" \
    test "$outside" = "Ingress/preview-routes/pr-12,Service/preview-routes/pr-12-game,Service/preview-routes/pr-12-web"
  # #56, as for each environment's Ingresses (below): the game by a Prefix on its Socket.IO path, no path rewritten.
  assert "deploy/preview: the game's path is a Prefix, and no annotation forwards or rewrites a path" \
    pq "[select(.kind == \"Ingress\")] | ((([.[0].spec.rules[0].http.paths[] | select(.backend.service.name == \"pr-12-game\") | .pathType] | join(\",\")) == \"Prefix\") and
      ([(.[0].metadata.annotations // {}) | keys | .[] | select(test(\"$path_rewrites\"))] | length == 0))"
  # With the ALB, the route stays in the preview's namespace, on its own Services.
  if preview_render pr-12 --set ingressClassName=alb >"$tmp/preview-alb.yaml" 2>/dev/null; then
    assert "deploy/preview (alb): one Ingress, in pr-12, to the preview's game and web, and no Service" \
      yq ea -e '([select(.kind == "Service")] | length == 0) and ([select(.kind == "Ingress")] | ((length == 1) and
        ((.[0].metadata.namespace // "pr-12") == "pr-12") and (.[0].spec.ingressClassName == "alb") and
        ((.[0].spec.rules[0].http.paths | map(.path + "=" + .backend.service.name) | join(",")) == "/socket.io=game,/=web")))' "$tmp/preview-alb.yaml"
  else
    bad "deploy/preview doesn't render with alb"
  fi
  assert "deploy/preview: nothing guarded from deletion (a preview goes whole)" \
    test -z "$(yq ea -N '.metadata.annotations["argocd.argoproj.io/sync-options"] // "" | select(test("Delete=false|Prune=false"))' "$preview_out")"
  assert "deploy/preview: its Postgres runs deploy/platform/postgres's image" \
    test "$(yq ea -N 'select(.kind == "Cluster") | .spec.imageName' "$preview_out")" = "$(yq '.image' "$root/deploy/platform/postgres/values.yaml")"
  assert "deploy/preview: Redis's password is a Secret, not a value in git" \
    pq 'select(.kind == "Secret" and .metadata.name == "redis") | .data.password | length > 40'
  managed_roles deploy/preview "$preview_out"
  for role in "${login_roles[@]}"; do
    role_login deploy/preview "$preview_out" pr-12 "$role"
    role_kept "previews.yaml: the base" "$root/deploy/argocd/apps/previews.yaml" \
      'select(.kind == "ApplicationSet" and .spec.template.spec.project == "previews-base") | .spec.template.spec.ignoreDifferences' "$role"
  done
else
  bad "deploy/preview renders: $(grep -m1 -v '^$' "$preview_out.err")"
fi
refuse_preview() { # refuse_preview <name> [namespace] [helm args...]: the render must fail
  local name=$1
  shift
  if preview_render "$@" >/dev/null 2>&1; then bad "deploy/preview accepts $name"; else pass=$((pass + 1)); fi
}
refuse_preview "another namespace than pr-<number>" pr-13
refuse_preview "the app namespace" rarebit
refuse_preview "another pull request's host" pr-12 --set-string origin=http://pr-13.preview.localhost:8090
refuse_preview "a host that only starts like the preview's" pr-12 --set-string origin=http://pr-123.preview.localhost:8090
refuse_preview "an origin with a path" pr-12 --set-string origin=http://pr-12.preview.localhost:8090/x
refuse_preview "no number" pr-12 --set-string number=
refuse_preview "a quota that allows a load balancer" pr-12 --set-string 'quota.services\.loadbalancers=1'
refuse_preview "an ingress class other than traefik or alb" pr-12 --set ingressClassName=nginx

# The runbook's step for removing a service deletes the kinds the services' project allows, no fewer.
want="$(yq 'select(.metadata.name == "rarebit") | .spec.namespaceResourceWhitelist[].kind | downcase' "$projects" | sort | tr '\n' ,)"
have="$(grep -oE 'delete [a-z,]+ -l app\.kubernetes\.io/name=' "$root/docs/runbooks/kind.md" | head -1 | cut -d' ' -f2 | tr ',' '\n' | sort | tr '\n' ,)"
assert "docs/runbooks/kind.md: removing a service deletes every kind the rarebit project allows (${have:-none})" test -n "$have" -a "$have" = "$want"
# So does prod's teardown, which deletes the services itself before the cluster goes (ADR 0058, 0075): a kind
# it missed (an Ingress) would keep its ALB, and the network's destroy would hang on it.
have="$(grep -oE '^ *local kinds=[a-z,]+$' "$root/platform/env.sh" | head -1 | cut -d= -f2 | tr ',' '\n' | sort | tr '\n' ,)"
assert "platform/env.sh: down deletes every kind the rarebit project allows (${have:-none})" test -n "$have" -a "$have" = "$want"
# And the runbook's manual teardown (docs/runbooks/eks.md), across its delete lines (ScaledObjects go on their own)
have="$(grep -oE 'delete [a-z,]+ -l app\.kubernetes\.io/part-of=rarebit' "$root/docs/runbooks/eks.md" | cut -d' ' -f2 | tr ',' '\n' | sort -u | tr '\n' ,)"
assert "docs/runbooks/eks.md: the manual teardown deletes every kind the rarebit project allows (${have:-none})" test -n "$have" -a "$have" = "$want"

# The nightly teardown's rights in the cluster (ADR 0151): the RBAC in deploy/platform/teardown-access, for the
# Kubernetes group the teardown role's EKS access entry puts it in (infra/modules/eks), instead of cluster admin. It
# must allow every call platform/env.sh down makes, or the nightly teardown stops half way with prod still billing;
# and nothing more: no Secret anywhere (Argo CD's say what it deploys, and from where), no exec, attach, port-forward,
# proxy, impersonation, escalation, token or node rights, no wildcard. The gitops unit's destroy runs no Helm
# uninstall (env.sh's forget_releases), so of Argo CD it needs only its two controllers stopped.
ta="$root/deploy/platform/teardown-access"
users="$(yq e -N 'select(.appProject == "teardown") | (filename | sub(".*/deploy/envs/"; "")) + " in " + .namespace' "$envs"/*/platform/*.yaml | sort | paste -sd, -)"
assert "the teardown project's one add-on is prod's teardown-access, in argocd (${users:-none})" \
  test "$users" = "prod/platform/teardown-access.yaml in argocd"
# The add-on is this folder of plain manifests and nothing else: no chart (the values Argo CD's cluster Secret may
# carry for an add-on would reach it), no Kustomize, no other file Argo CD would apply.
assert "deploy/envs/prod/platform/teardown-access.yaml: the folder deploy/platform/teardown-access, nothing more" \
  test "$(yq -o=json -I0 '.' "$envs/prod/platform/teardown-access.yaml")" = '{"addon":"teardown-access","namespace":"argocd","appProject":"teardown","createNamespace":false,"manifests":"deploy/platform/teardown-access"}'
ta_files="$(cd "$ta" && find . -mindepth 1 | sort | paste -sd' ' -)"
assert "deploy/platform/teardown-access: its four manifests and no other file ($ta_files)" \
  test "$ta_files" = "./argocd.yaml ./cluster.yaml ./logging.yaml ./rarebit.yaml"
project_lists_kinds "prod/teardown-access" teardown "$ta"/*.yaml
group="$(sed -n 's/^ *kubernetes_groups *= *\["\([a-z0-9-]*\)"\]$/\1/p' "$root/infra/modules/eks/main.tf")"
assert "infra/modules/eks: the teardown's access entry puts it in one Kubernetes group (${group:-none})" \
  test -n "$group" -a "$(wc -l <<<"$group")" = 1
# Only these files give the group rights: no other manifest, chart's values or policy names it (this check does).
# Argo CD's values name it once, as the roles of that name its sync account may bind and escalate (ADR 0156;
# deploy/test/sync-accounts.sh checks that rule against these files), and nowhere else.
elsewhere="$(grep -rlE "(^|[^a-z0-9-])$group([^a-z0-9-]|\$)" "$root/deploy" "$root/platform/policies" |
  grep -v -e "^$ta/" -e "^$root/deploy/test/render.sh$" -e "^$root/deploy/argocd/values.yaml$" | sed "s|^$root/||" | paste -sd' ' -)"
assert "the group $group is named only in deploy/platform/teardown-access${elsewhere:+ (also: $elsewhere)}" test -n "$group" -a -z "$elsewhere"
in_values="$(grep -cE "(^|[^a-z0-9-])$group([^a-z0-9-]|\$)" "$root/deploy/argocd/values.yaml")"
# shellcheck disable=SC2016 # yq's own $g
sync_names="$(g="$group" yq -o=json -I0 '[.extraObjects[] | select(.kind == "ClusterRole" and .metadata.name == "argocd-sync-teardown") |
  .rules[] | select(.resourceNames // [] | contains([strenv(g)])) | {"verbs": .verbs, "resourceNames": .resourceNames}]' "$root/deploy/argocd/values.yaml")"
assert "deploy/argocd/values.yaml names $group once, as what argocd-sync-teardown binds and escalates (${in_values} lines: $sync_names)" \
  test "$in_values" = 1 -a "$sync_names" = "[{\"verbs\":[\"bind\",\"escalate\"],\"resourceNames\":[\"$group\"]}]"
roles="$(yq e -N 'select(.kind != null) | (.metadata.namespace // "-") + " " + .kind + "/" + .metadata.name + (if has("roleRef") then " -> " +
  .roleRef.kind + "/" + .roleRef.name + " for " + (.subjects | map(.kind + "/" + .name) | join(",")) else "" end)' "$ta"/*.yaml | sort | paste -sd';' -)"
want_roles="- ClusterRole/rarebit-teardown;- ClusterRoleBinding/rarebit-teardown -> ClusterRole/rarebit-teardown for Group/$group"
for ns in argocd logging rarebit; do
  want_roles+=";$ns Role/rarebit-teardown;$ns RoleBinding/rarebit-teardown -> Role/rarebit-teardown for Group/$group"
done
assert "teardown-access: one ClusterRole and a Role in argocd, logging and rarebit, each bound to the group $group alone (${roles:-none})" \
  test "$roles" = "$want_roles"
# Each object exactly as the checks below read it: a name (and a namespace) without labels or annotations (a
# ClusterRole aggregates other roles' rules by label), no aggregationRule, and rules of apiGroups, resources, verbs
# and resourceNames only: no nonResourceURLs, and a resourceNames that is never empty (an empty list allows every
# name) and holds only object names (no "*", no ""; yq would read "*" in a comparison as a wildcard).
misshapen="$(yq e -N 'select(.kind != null) | select((
  (((.metadata | keys | sort | join(",")) == "name") or ((.metadata | keys | sort | join(",")) == "name,namespace")) and
  ((((.kind == "Role") or (.kind == "ClusterRole")) and ((keys | sort | join(",")) == "apiVersion,kind,metadata,rules") and
    ((.rules | length) > 0) and (.rules | all_c(
      (((keys - ["apiGroups", "resources", "resourceNames", "verbs"]) | length) == 0) and has("apiGroups") and has("resources") and
      has("verbs") and ((has("resourceNames") | not) or (((.resourceNames | length) > 0) and (.resourceNames | all_c(test("^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$")))))))) or
   (((.kind == "RoleBinding") or (.kind == "ClusterRoleBinding")) and ((keys | sort | join(",")) == "apiVersion,kind,metadata,roleRef,subjects")))
  ) | not) | .kind + "/" + .metadata.name' "$ta"/*.yaml | paste -sd' ' -)"
assert "teardown-access: each object has a plain name, and each rule only groups, resources, verbs and named objects${misshapen:+ (not: $misshapen)}" \
  test -z "$misshapen"
# grants: one line per grant, "<namespace, or - cluster-wide> <group>/<resource> <verb> <names, or *>" (yq e, one
# document at a time: yq ea pairs every document's fields with every other's)
# shellcheck disable=SC2016 # yq's own $ns, $names, $g, $res and $v, not shell expansions
grants="$(yq e -N 'select(.kind == "Role" or .kind == "ClusterRole") | (.metadata.namespace // "-") as $ns | .rules[] |
  (.resourceNames // ["*"] | join(",")) as $names | .apiGroups[] as $g | .resources[] as $res | .verbs[] as $v |
  $ns + " " + $g + "/" + $res + " " + $v + " " + $names' "$ta"/*.yaml | sort)"
# grants_to <namespace or -> <group/resource> <verb> <name, or any>: a grant allows that verb on that object (any:
# on every object, which only a grant without names does)
grants_to() { awk -v ns="$1" -v r="$2" -v v="$3" -v n="$4" \
  '$1 == ns && $2 == r && $3 == v && ($4 == "*" || index("," $4 ",", "," n ",")) { found = 1 } END { exit !found }' <<<"$grants"; }
# plural <Kind>: its resource, as the API names it
plural() { local k="${1,,}"; case "$k" in *y) echo "${k%y}ies" ;; *s) echo "${k}es" ;; *) echo "${k}s" ;; esac; }
risky="$(awk '$3 ~ /^(\*|escalate|bind|impersonate|deletecollection)$/ || $2 ~ /^\*\// || $2 ~ /\/\*$/ ||
  $2 ~ /^\/(nodes|nodes\/.*|pods\/.*|services\/proxy|serviceaccounts\/token|secrets)$/ || ($2 == "/pods" && $3 !~ /^(get|list|watch)$/) ||
  ($3 == "create" && $2 != "postgresql.cnpg.io/backups") ||
  ($3 ~ /^(update|patch)$/ && $2 !~ /^(\/persistentvolumes|keda\.sh\/scaledobjects|apps\/(deployments|statefulsets)\/scale)$/)' <<<"$grants")"
assert "teardown-access: no wildcard, escalation, impersonation, exec, port-forward, proxy, token, node or Secret right; it creates only a Postgres Backup and changes only volumes, ScaledObjects and two scales${risky:+ (has: $(tr '\n' ';' <<<"$risky"))}" \
  test -n "$grants" -a -z "$risky"
# What env.sh down does (its calls, with their names taken from it where it names them). need records each call,
# so that every grant can be checked against them after.
missing=""
needed=""
need() {
  needed+="$1 $2 $3 $4"$'\n'
  grants_to "$@" || missing+="${missing:+; }$*"
}
while IFS=/ read -r g k; do
  for v in get list watch delete; do need rarebit "$g/$(plural "$k")" "$v" any; done
done < <(yq 'select(.metadata.name == "rarebit") | .spec.namespaceResourceWhitelist[] | .group + "/" + .kind' "$projects")
need rarebit keda.sh/scaledobjects patch any
for v in get list watch delete; do need rarebit postgresql.cnpg.io/clusters "$v" rarebit-pg; done
for v in get list watch create delete; do need rarebit postgresql.cnpg.io/backups "$v" any; done
need rarebit /persistentvolumeclaims list any
for v in get list patch; do need - /persistentvolumes "$v" any; done
while IFS= read -r name; do
  need - /namespaces get "$name"
done < <(grep -oE 'kc get namespace [a-z0-9-]+' "$root/platform/env.sh" | cut -d' ' -f4 | sort -u)
while IFS= read -r name; do
  need - apiextensions.k8s.io/customresourcedefinitions get "$name"
done < <(grep -oE '\]=[a-z0-9-]+\.[a-z0-9.-]+|kc get crd [a-z0-9-]+\.[a-z0-9.-]+' "$root/platform/env.sh" | sed -E 's/.*[= ]//' | sort -u)
for v in get list watch delete; do need - karpenter.sh/nodepools "$v" any; need - karpenter.k8s.aws/ec2nodeclasses "$v" any; done
need - karpenter.sh/nodeclaims list any
while read -r kind name; do
  need argocd "apps/${kind}s" get "$name"
  need argocd "apps/${kind}s/scale" patch "$name"
done < <(grep -oE 'kc -n argocd scale (statefulset|deployment) [a-z0-9-]+' "$root/platform/env.sh" | cut -d' ' -f5,6)
for v in list watch; do need argocd /pods "$v" any; done
for v in get list watch delete; do need logging apps/statefulsets "$v" loki; need logging /persistentvolumeclaims "$v" any; done
assert "teardown-access: it allows every call platform/env.sh down makes in the cluster${missing:+ (not: $missing)}" test -z "$missing"
# And it grants nothing those calls don't use: each grant's namespace, resource and verb is a call's, and where the
# calls name their objects, the grant names those objects only (a grant without names would reach every other).
extra="$(awk 'NR == FNR { k = $1 " " $2 " " $3; used[k] = 1; if ($4 == "any") every[k] = 1; else names[k] = names[k] "," $4 ","; next }
  { k = $1 " " $2 " " $3
    if (!(k in used)) { print $0; next }
    if (k in every) next
    if ($4 == "*") { print $0 " (every name)"; next }
    n = split($4, a, ","); for (i = 1; i <= n; i++) if (!index(names[k], "," a[i] ",")) print k " " a[i] }' \
  <(grep . <<<"$needed" | sort -u) <(grep . <<<"$grants"))"
assert "teardown-access: each right it grants is one env.sh down uses, by name where it names the object${extra:+ (not: $(tr '\n' ';' <<<"$extra"))}" \
  test -n "$needed" -a -z "$extra"

# Where alerts go (ADR 0110) and the teardown trigger's App (ADR 0118): the parameters infra/live/_global/shared.hcl
# names are the ones the _global/alerting and _global/teardown-trigger units write and prod's External Secrets role
# may read, by exact ARN. Under /rarebit/global/, the ExternalSecrets read exactly those, each into the one Secret
# its reader mounts (optional), and each stays Ready while its parameter is missing (deletionPolicy Delete with
# creationPolicy Owner), so an up isn't held on it; and env.sh up warns about each. A renamed parameter on one side
# only would leave the other reading nothing.
shared_params() { sed -n "/^ *$1 *= *{/,/}/s/^ *[a-z_]* *= *\"\(\/[^\"]*\)\".*/\1/p" "$root/infra/live/_global/shared.hcl" | sort | tr '\n' ' '; }
want_alerts="$(shared_params alerting_parameters)"
want_trigger="$(shared_params teardown_trigger_parameters)"
assert "infra/live/_global/shared.hcl names two alerting parameters (${want_alerts:-none})" test "$(wc -w <<<"$want_alerts")" -eq 2
assert "infra/live/_global/shared.hcl names two teardown trigger parameters (${want_trigger:-none})" test "$(wc -w <<<"$want_trigger")" -eq 2
want="$(tr ' ' '\n' <<<"$want_alerts $want_trigger" | grep . | sort | tr '\n' ' ')"
global_es='select(.kind == "ExternalSecret" and ([.spec.data[]?.remoteRef.key | select(test("^/rarebit/global/"))] | length) > 0)'
have="$(yq ea -N "$global_es | .spec.data[].remoteRef.key" "$root"/deploy/platform/*/*.yaml 2>/dev/null | sort | tr '\n' ' ')"
assert "the ExternalSecrets read exactly shared.hcl's parameters under /rarebit/global/ (${have:-none})" test -n "$have" -a "$have" = "$want"
for f in "$root"/deploy/platform/*/*.yaml; do
  yq ea -e "$global_es" "$f" >/dev/null 2>&1 || continue
  id="${f#"$root"/}"
  keys="$(yq ea -N "$global_es | .spec.data[].remoteRef.key" "$f" | sort | tr '\n' ' ')"
  assert "$id: a missing parameter leaves it Ready (deletionPolicy Delete, creationPolicy Owner, no dataFrom)" \
    yq ea -e "$global_es | ((.spec.target.deletionPolicy == \"Delete\") and (.spec.target.creationPolicy == \"Owner\") and (has(\"dataFrom\") | not))" "$f"
  secret="$(yq ea -N "$global_es | .spec.target.name" "$f")"
  if [ "$keys" = "$want_trigger" ]; then
    # The App's key reaches only the trigger's own namespace, and only its CronJobs mount it.
    assert "$id: in deploy/platform/teardown-trigger, in teardown-trigger, for the trigger only" \
      yq ea -e "$global_es | ((\"$id\" | test(\"^deploy/platform/teardown-trigger/\")) and (.metadata.namespace == \"teardown-trigger\") and (.spec.target.name == \"teardown-trigger-app\"))" "$f"
    assert "deploy/platform/teardown-trigger: both CronJobs mount the Secret $secret, optional, read-only" \
      test "$(yq ea -N "select(.kind == \"CronJob\") | .spec.jobTemplate.spec.template.spec.volumes[] | select(.secret.secretName == \"$secret\" and .secret.optional == true) | .name" "$root"/deploy/platform/teardown-trigger/cronjobs.yaml | wc -l)" -eq 2
  else
    assert "$id: in deploy/platform/external-secrets-config, in monitoring, for Alertmanager only" \
      yq ea -e "$global_es | ((\"$id\" | test(\"^deploy/platform/external-secrets-config/\")) and (.metadata.namespace == \"monitoring\") and (.spec.target.name | test(\"^alertmanager-\")) and ([.spec.data[].remoteRef.key | select(test(\"^/rarebit/global/alerting/\") | not)] | length == 0))" "$f"
    assert "$id: Alertmanager mounts its Secret $secret, optional" \
      yq -e ".alertmanager.alertmanagerSpec.volumes[] | select((.secret.secretName == \"$secret\") and (.secret.optional == true))" "$root/deploy/platform/kube-prometheus-stack/values.yaml"
  fi
done
for p in $want; do
  assert "platform/env.sh: up warns when $p is missing" grep -qF "$p" "$root/platform/env.sh"
done

# The teardown trigger (ADR 0118): prod only; its two CronJobs run the same script, one suspended for checks;
# and the script passes its tests, run on the exact text the ConfigMap holds.
trigger="$root/deploy/platform/teardown-trigger"
assert "the teardown trigger is a prod add-on only" \
  test "$(grep -lx 'addon: teardown-trigger' "$envs"/*/platform/*.yaml | sed "s|$envs/||" | tr '\n' ' ')" = "prod/platform/teardown-trigger.yaml "
assert "deploy/platform/teardown-trigger: dispatch runs on teardown.yml's own schedule, check is suspended" \
  yq ea -e '[select(.kind == "CronJob")] | ((length == 2) and
    ((map(select(.metadata.name == "teardown-trigger" and .spec.suspend != true and .spec.timeZone == "Etc/UTC" and
      ((.spec.jobTemplate.spec.template.spec.containers[0].env[] | select(.name == "MODE") | .value) == "dispatch"))) | length) == 1) and
    ((map(select(.metadata.name == "teardown-trigger-check" and .spec.suspend == true and
      ((.spec.jobTemplate.spec.template.spec.containers[0].env[] | select(.name == "MODE") | .value) == "check"))) | length) == 1))' "$trigger/cronjobs.yaml"
schedule="$(yq '.on.schedule[0].cron' "$root/.github/workflows/teardown.yml")"
assert "the trigger's schedule is teardown.yml's ($schedule)" \
  test "$(yq ea -N 'select(.metadata.name == "teardown-trigger") | .spec.schedule' "$trigger/cronjobs.yaml")" = "$schedule"
assert "the trigger's pods: no service account token, non-root, read-only root, no privilege" \
  yq ea -e '[select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec] | ((length == 2) and all_c(
    (.automountServiceAccountToken == false) and (.securityContext.runAsNonRoot == true) and
    (.containers | all_c((.securityContext.readOnlyRootFilesystem == true) and (.securityContext.allowPrivilegeEscalation == false) and
      ((.securityContext.capabilities.drop | length) == 1) and (.securityContext.capabilities.drop[0] == "ALL")))))' "$trigger/cronjobs.yaml"
# The trigger runs the game's own runtime image (apps/game/Dockerfile), so the game's CVE refreshes move it too.
game_runtime="$(sed -n 's/^FROM \(gcr\.io\/distroless\/nodejs[^ ]*\).*/\1/p' "$root/apps/game/Dockerfile" | tail -1)"
assert "the trigger's image is the game's runtime image (${game_runtime:-none})" \
  test "$(yq ea -N 'select(.kind == "CronJob") | .spec.jobTemplate.spec.template.spec.containers[].image' "$trigger/cronjobs.yaml" | sort -u)" = "$game_runtime"
assert "the global parameters' fence is bound and denies (platform/policies/global-parameters-fence.yaml)" \
  yq ea -e '[select(.kind == "ValidatingAdmissionPolicyBinding" and .spec.policyName == "global-parameters-fence" and ((.spec.validationActions | length) == 1) and (.spec.validationActions[0] == "Deny"))] | length == 1' "$root/platform/policies/global-parameters-fence.yaml"
yq '.data["dispatch.mjs"]' "$trigger/script.yaml" >"$tmp/dispatch.mjs"
assert_shown "deploy/platform/teardown-trigger: the script's tests (deploy/test/teardown-trigger.test.mjs)" \
  env SCRIPT="$tmp/dispatch.mjs" node --test "$here/teardown-trigger.test.mjs"

# Argo CD's sync accounts (ADR 0156): each project syncs as its own ServiceAccount, whose role holds exactly the
# kinds that project's renders hold (deploy/test/sync-accounts.sh). The renders, by project: each environment's
# add-ons by their appProject (and the namespace Argo CD creates for one), its services (rarebit; a preview's,
# previews), a preview's base (previews-base), and deploy/argocd/apps (root).
# An add-on's chart is rendered again here as Argo CD renders it on a running cluster: with its crds/ folder (which
# helm template leaves out), and with the API versions of every CRD the environment's add-ons bring, so a template
# that checks for one (.Capabilities) renders too. Each chart is pulled once.
sync_charts="$tmp/sync-charts"
mkdir -p "$sync_charts"
sync_chart() { # sync_chart <add-on file> <out> [helm template args...]: the chart as Argo CD renders it
  local f=$1 out=$2 name repo version dir try from file values=()
  shift 2
  while IFS= read -r file; do values+=(-f "$file"); done < <(chart_values "$f")
  name="$(yq '.chart.name' "$f")" repo="$(yq '.chart.repoURL' "$f")" version="$(yq '.chart.version' "$f")"
  dir="$sync_charts/$name-$version"
  from=("$name" --repo "$repo")
  [[ $repo == https://* ]] || from=("oci://$repo/$name")
  for try in 1 2 3; do
    [ -d "$dir/$name" ] && break
    rm -rf "$dir" && helm pull "${from[@]}" --version "$version" --untar -d "$dir" >"$out.err" 2>&1 && break
    [ "$try" = 3 ] || sleep $((try * 5))
  done
  [ -d "$dir/$name" ] || return 1
  helm template "$(yq '.addon' "$f")" "$dir/$name" --kube-version 1.37.0 -n "$(yq '.namespace' "$f")" --include-crds \
    "${values[@]}" "$@" >"$out" 2>"$out.err"
}
sync_list="$tmp/sync-projects.txt"
for env in "${environments[@]}"; do
  # First every chart with its CRDs, then again with the API versions they and the folders' CRDs serve.
  for f in "$envs/$env"/platform/*.yaml; do
    [ -e "$f" ] && [ "$(yq 'has("chart")' "$f")" = true ] || continue
    sync_chart "$f" "$tmp/crds_${env}_$(yq '.addon' "$f").yaml" ||
      bad "$env/$(yq '.addon' "$f"): its chart renders with its CRDs: $(grep -m1 -v '^$' "$tmp/crds_${env}_$(yq '.addon' "$f").yaml.err")"
  done
  served=()
  # shellcheck disable=SC2016 # jq's own syntax
  mapfile -t served < <(cat "$tmp"/crds_"${env}"_*.yaml "$tmp"/folder_"${env}"_*.yaml 2>/dev/null | yq ea -N -o=json -I=0 'select(.kind == "CustomResourceDefinition")' |
    jq -r '.spec as $s | $s.versions[] | select(.served) | "--api-versions=\($s.group)/\(.name)/\($s.names.kind)"' | LC_ALL=C sort -u)
  for f in "$envs/$env"/platform/*.yaml; do
    [ -e "$f" ] || continue
    addon="$(yq '.addon' "$f")"
    project="$(yq '.appProject' "$f")"
    if [ "$(yq 'has("chart")' "$f")" = true ]; then
      out="$tmp/sync_${env}_$addon.yaml"
      if sync_chart "$f" "$out" "${served[@]}"; then
        echo "$project $out"
      else
        bad "$env/$addon: its chart renders with the cluster's CRDs served: $(grep -m1 -v '^$' "$out.err")"
      fi
    elif [ -e "$tmp/folder_${env}_$addon.yaml" ]; then
      echo "$project $tmp/folder_${env}_$addon.yaml"
    fi
    [ "$(yq '.createNamespace' "$f")" = true ] && echo "$project +namespaces"
  done
  for svc in "${services[@]}"; do
    out="$tmp/${env}_${svc}.yaml"
    [ -e "$out" ] || continue
    if [ "$env" = preview ]; then echo "previews $out"; else echo "rarebit $out"; fi
  done
done >"$sync_list"
echo "previews-base $preview_out" >>"$sync_list"
for f in "$root"/deploy/argocd/apps/*.yaml; do echo "root $f"; done >>"$sync_list"
# Traefik routes to ExternalName Services (a preview's route, ADR 0166), which name any host: only the preview base
# renders one, into preview-routes, to its own game and web (checked above).
external="$(while read -r project out; do
  [ "$out" = +namespaces ] || yq e -N 'select(.kind == "Service" and .spec.type == "ExternalName") | (.metadata.namespace // "?") + "/" + .metadata.name' "$out" |
    sed "s|^|$project |"
done <"$sync_list" | LC_ALL=C sort -u | paste -sd, -)"
assert "no render but a preview's base has an ExternalName Service (${external:-none})" \
  test "$external" = "previews-base preview-routes/pr-12-game,previews-base preview-routes/pr-12-web"
assert_shown "deploy/argocd: each project syncs as its own account, with exactly the kinds its renders hold (deploy/test/sync-accounts.sh)" \
  bash "$here/sync-accounts.sh" "$argocd_out" "$sync_list" "$projects" "$root/deploy/argocd/root.yaml"

# --- Part 2: every workload, and the one load balancer ------------------------------------------------
pod='select(.kind == "Deployment" or .kind == "Job") | .spec.template.spec'
for id in "${renders[@]}"; do
  env="${id%%/*}"
  svc="${id#*/}"
  f="$tmp/${env}_${svc}.yaml"
  q() { yq ea "$1" "$f"; }
  cat="$(catalog_of "$svc")"
  assert "$id: has a catalog entry" test -f "$cat"
  assert "$id: one workload" test "$(q '[select(.kind == "Deployment" or .kind == "Job")] | length')" = 1
  assert "$id: runs as non-root" test "$(q "$pod | .securityContext.runAsNonRoot")" = true
  assert "$id: seccomp RuntimeDefault" test "$(q "$pod | .securityContext.seccompProfile.type")" = RuntimeDefault
  assert "$id: no service account token" test "$(q "$pod | .automountServiceAccountToken")" = false
  assert "$id: read-only root filesystem" test "$(q "$pod | .containers[0].securityContext.readOnlyRootFilesystem")" = true
  assert "$id: no privilege escalation" test "$(q "$pod | .containers[0].securityContext.allowPrivilegeEscalation")" = false
  assert "$id: drops every capability" test "$(q "$pod | .containers[0].securityContext.capabilities.drop | join(\",\")")" = ALL
  assert "$id: nothing from the node, no projected token" \
    test "$(q "[$pod | .volumes[]? | select(has(\"hostPath\") or has(\"projected\"))] | length")" = 0
  assert "$id: requests CPU and memory, and limits memory" \
    test "$(q "$pod | .containers[0].resources | (.requests.cpu != null and .requests.memory != null and .limits.memory != null)")" = true
  assert "$id: the image is pinned by digest" bash -c "[[ \"\$(yq ea '$pod | .containers[0].image' '$f')\" == *@sha256:* ]]"
  # Labels: CLAUDE.md → Conventions, the owner and tier from the catalog
  want_owner="$(yq '.spec.owner | sub("^user:"; "")' "$cat" 2>/dev/null)"
  want_tier="$(yq '.metadata.labels.tier' "$cat" 2>/dev/null)"
  for kind in "$(q 'select(.kind == "Deployment" or .kind == "Job") | .kind')" Service ServiceAccount Ingress ServiceMonitor ScaledObject; do
    [ "$(q "[select(.kind == \"$kind\")] | length")" = 0 ] && continue
    labels="$(q "select(.kind == \"$kind\") | .metadata.labels")"
    assert "$id $kind: part-of rarebit" test "$(yq '.["app.kubernetes.io/part-of"]' <<<"$labels")" = rarebit
    # prod's teardown deletes the services by these two labels (platform/env.sh down)
    assert "$id $kind: managed-by Helm" test "$(yq '.["app.kubernetes.io/managed-by"]' <<<"$labels")" = Helm
    assert "$id $kind: name label" test "$(yq '.["app.kubernetes.io/name"]' <<<"$labels")" = "$svc"
    assert "$id $kind: owner $want_owner (catalog)" test "$(yq '.owner' <<<"$labels")" = "$want_owner"
    assert "$id $kind: tier $want_tier (catalog)" test "$(yq '.tier' <<<"$labels")" = "$want_tier"
  done
  pod_labels='select(.kind == "Deployment" or .kind == "Job") | .spec.template.metadata.labels'
  assert "$id: pod labels carry owner and tier too" test "$(q "$pod_labels | (.owner + \"/\" + .tier)")" = "$want_owner/$want_tier"
  # A chart release alone must never restart a pod.
  assert "$id: no chart version in the pod's labels" test "$(q "$pod_labels | has(\"helm.sh/chart\")")" = false
  # One sync wave per service (ADR 0059): a later wave makes every sync wait for the earlier one's health.
  assert "$id: no sync waves" test "$(q '[.metadata.annotations["argocd.argoproj.io/sync-wave"] | select(. != null)] | length' | sort -u | tr -d '\n')" = 0
  if ours "$svc"; then
    img="$(image_of "$svc")"
    repo="rarebit/$img"
    assert "$id: image $repo from the install-time registry" \
      bash -c "[[ \"\$(yq ea '$pod | .containers[0].image' '$f')\" == '$our_registry/$repo:'* ]]"
  fi
  if [ "$(q 'select(.kind == "Deployment") | .kind')" = Deployment ]; then
    assert "$id: a readiness probe" test "$(q "$pod | .containers[0].readinessProbe != null")" = true
    assert "$id: a liveness probe" test "$(q "$pod | .containers[0].livenessProbe != null")" = true
    # A liveness probe that gives up in under 10 s restarts pods on one slow GC pause or node hiccup.
    assert "$id: liveness tolerates 10 s of failures" \
      test "$(q "$pod | .containers[0].livenessProbe | (.failureThreshold * .periodSeconds) >= 10")" = true
  fi
done

# The one load balancer, in deploy/apps and in each environment: every Ingress joins IngressGroup
# rarebit with the same group settings (CLAUDE.md rule 6), and only the game and the web UI have one. Behind Traefik
# (kind, the server) the validator has one too, for its two public files alone: the counts of the answers (ADR 0192)
# and the words players voted in (ADR 0195).
for set in - "${environments[@]}"; do
  ingresses="$(for id in "${renders[@]}"; do
    [ "${id%%/*}" = "$set" ] || continue
    yq ea -o=json -I0 'select(.kind == "Ingress") | {"svc": "'"${id#*/}"'", "class": .spec.ingressClassName, "a": .metadata.annotations, "paths": [.spec.rules[].http.paths[] | .path], "types": [.spec.rules[].http.paths[] | .pathType], "ports": [.spec.rules[].http.paths[].backend.service.port.name]}' "$tmp/${set}_${id#*/}.yaml"
  done | jq -s -c 'map(select(has("svc")))')" # yq prints an empty object for a file with no Ingress
  label="${set/#-/deploy\/apps}"
  [ "$set" != - ] && [ "$ingresses" = "[]" ] && continue
  # One entry point per environment: the ALB in AWS, Traefik on kind and on the server, never half and half.
  assert "$label: every Ingress has the same class" test "$(jq '[.[].class] | unique | length' <<<"$ingresses")" = 1
  class="$(jq -r '.[0].class' <<<"$ingresses")"
  if [ "$class" = alb ]; then
    assert "$label: only game and web have an Ingress" test "$(jq -c '[.[].svc] | sort' <<<"$ingresses")" = '["game","web"]'
  else
    assert "$label: only game, web and the validator have an Ingress" \
      test "$(jq -c '[.[].svc] | sort' <<<"$ingresses")" = '["game","validator","web"]'
    # The validator's API and its /metrics are for the cluster alone: two paths of it are public, and a Prefix would
    # let in whatever a later version serves under it.
    assert "$label: the validator's only Ingress paths are /answer-counts.json and /voted-words.json, Exact" \
      test "$(jq -c '[.[] | select(.svc == "validator") | [.paths, .types]] | first' <<<"$ingresses")" = '[["/answer-counts.json","/voted-words.json"],["Exact","Exact"]]'
  fi
  assert "$label: the game takes /socket.io, the web UI /" \
    test "$(jq -c 'map({(.svc): .paths}) | add | [.game, .web]' <<<"$ingresses")" = '[["/socket.io"],["/"]]'
  if [ "$class" = alb ]; then
    assert "$label: every Ingress joins IngressGroup rarebit" test "$(jq '[.[].a["alb.ingress.kubernetes.io/group.name"] == "rarebit"] | all' <<<"$ingresses")" = true
    assert "$label: every Ingress has the same group settings" \
      test "$(jq '[.[].a | del(.["alb.ingress.kubernetes.io/group.order"], .["alb.ingress.kubernetes.io/target-group-attributes"])] | unique | length' <<<"$ingresses")" = 1
    assert "$label: every Ingress targets pod IPs and checks /readyz" \
      test "$(jq '[.[].a | .["alb.ingress.kubernetes.io/target-type"] == "ip" and .["alb.ingress.kubernetes.io/healthcheck-path"] == "/readyz"] | all' <<<"$ingresses")" = true
    # AWS's own rule, which no schema check sees: CreateTargetGroup fails unless timeout < interval.
    assert "$label: every health check times out before its next interval" \
      test "$(jq '[.[].a | (.["alb.ingress.kubernetes.io/healthcheck-timeout-seconds"] // "5" | tonumber) < (.["alb.ingress.kubernetes.io/healthcheck-interval-seconds"] // "15" | tonumber)] | all' <<<"$ingresses")" = true
    assert "$label: the ALB tries the game's path before the web UI's /" \
      test "$(jq -c 'map({(.svc): (.a["alb.ingress.kubernetes.io/group.order"] | tonumber)}) | add | .game < .web' <<<"$ingresses")" = true
  else
    # Traefik reads none of the ALB's annotations: they'd say what nothing does (ADR 0187). It tries the longest path
    # first, so the game's needs no order.
    assert "$label: Traefik's Ingresses have no annotation" test "$(jq '[.[].a // {} | keys[]] | length' <<<"$ingresses")" = 0
  fi
  assert "$label: no Ingress routes to a metrics port" test "$(jq '[.[].ports[]] | index("metrics") == null' <<<"$ingresses")" = true
  # #56: the game answers /metrics, /readyz, /healthz and /version on the port players reach, at those exact
  # paths only. Players reach it through its Socket.IO path alone: a Prefix rule on the path the game serves
  # Socket.IO at (anything under it goes to Socket.IO, never to those endpoints), and no rule on any Ingress
  # that forwards elsewhere or rewrites a path on the way (an ALB action, condition or transform; a Traefik
  # middleware).
  if [ -f "$tmp/${set}_game.yaml" ]; then
    socket_path="$(yq ea -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "SOCKET_PATH") | .value' "$tmp/${set}_game.yaml")"
    assert "$label: the game's one Ingress path is a Prefix on its SOCKET_PATH (${socket_path:-/socket.io})" \
      test "$(jq -c '[.[] | select(.svc == "game") | [.paths, .types]] | first' <<<"$ingresses")" = "[[\"${socket_path:-/socket.io}\"],[\"Prefix\"]]"
    # The game counts players by the X-Forwarded-For entry its one proxy appends (ADR 0130). Another hop count,
    # or a load balancer writing that header another way, and every player counts as a load balancer address.
    hops="$(yq ea -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "TRUSTED_PROXY_HOPS") | .value' "$tmp/${set}_game.yaml")"
    assert "$label: the game trusts one proxy, the one in front of it (TRUSTED_PROXY_HOPS ${hops:-unset})" test "$hops" = 1
  fi
  assert "$label: no Ingress changes how the ALB writes X-Forwarded-For (no xff load-balancer attribute)" \
    test "$(jq '[.[].a["alb.ingress.kubernetes.io/load-balancer-attributes"] // "" | test("xff")] | any' <<<"$ingresses")" = false
  if [ "$set" = prod ] && [ -f "$tmp/prod_game.yaml" ]; then
    overrides="$(yq ea -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | .name | select(test("^RATE_LIMIT_|^MAX_CONNECTIONS_PER_IP$"))' "$tmp/prod_game.yaml" | tr '\n' ' ')"
    assert "prod: the game runs the default per-address limits (overridden: ${overrides:-none})" test -z "$overrides"
  fi
  assert "$label: no Ingress forwards or rewrites a path by annotation" \
    test "$(jq "[.[].a // {} | keys[] | select(test(\"$path_rewrites\"))] | length" <<<"$ingresses")" = 0
done

# The app namespace's network (ADR 0174): deploy/platform/network-policies, in each environment that runs it. First
# each policy as one line (deploy/test/netpol.jq): the list is the policy, so a rule added, widened or dropped fails.
# Then connections, tried offline against the policies as rendered. Allowed: every path the services' renders imply
# (a *_URL naming another service, a Postgres Secret, a ServiceMonitor's port, an Ingress's backend), and Postgres's
# own (its operator, the API, S3). Refused: every other pair of a pod and a port the namespace listens on, from its
# own pods, a pod no path names, a pod of another namespace, Prometheus and the entry points; and the internet. The
# kind proof tries some of the same live (docs/runbooks/network-policies.md).
public_subnets="$(grep -E '^[[:space:]]*public_subnets[[:space:]]*=' "$root/infra/live/prod/network/terragrunt.hcl" |
  grep -oE '[0-9]+([.][0-9]+){3}/[0-9]+' | LC_ALL=C sort | paste -sd' ' -)"
assert "infra/live/prod/network: two public subnets, where the ALB is (${public_subnets:-none})" test "$(wc -w <<<"$public_subnets")" = 2
url_re='^[a-z][a-z0-9+.-]*://([^@/]*@)?([a-z0-9-]+)(:([0-9]+))?(/|$)'
# np_pod <service>: its pods, as netpol.jq takes an endpoint (the namespace $ns, the labels its render gives them)
np_pod() { yq ea -o=json -I=0 "select(.kind == \"Deployment\" or .kind == \"Job\") | {\"ns\": \"$ns\", \"labels\": .spec.template.metadata.labels}" "$tmp/${env}_$1.yaml"; }
# np_port <service> <its Service's port, by number or name>: the container port behind it
np_port() {
  local t
  t="$(yq ea -N "select(.kind == \"Service\") | .spec.ports[] | select((.port | tostring) == \"$2\" or .name == \"$2\") | .targetPort" "$tmp/${env}_$1.yaml")"
  [[ $t =~ ^[0-9]+$ ]] || t="$(yq ea -N "select(.kind == \"Deployment\" or .kind == \"Job\") | .spec.template.spec.containers[].ports[]? | select(.name == \"$t\") | .containerPort" "$tmp/${env}_$1.yaml")"
  printf '%s' "$t"
}
# np_case <allow|deny> <name> <from> <to> <port> [protocol]: one connection to try
np_case() { printf '{"want":"%s","name":"%s","src":%s,"dst":%s,"port":%s,"proto":"%s"}\n' "$1" "$2" "$3" "$4" "$5" "${6:-TCP}" >>"$cases"; }
np_paths_aws='alb [Ingress] game+web; in from 10.40.0.0/24 | 10.40.1.0/24 @ TCP/8080
postgres-pod-identity [Egress] cnpg.io/cluster=rarebit-pg; out to 169.254.170.23/32 @ TCP/80'
np_envs=""
for env in "${environments[@]}"; do
  [ -f "$envs/$env/platform/network-policies.yaml" ] || continue
  np_envs+="$env "
  np_out="$tmp/folder_${env}_network-policies.yaml"
  [ -s "$np_out" ] || { bad "$env/network-policies: not rendered"; continue; }
  # Prod's paths to and from addresses of AWS's own are a folder that only prod runs (ADR 0188)
  np_aws=""
  [ "$env" != prod ] || np_aws="$(printf '%s\n' "$np_paths_aws")"$'\n'
  assert "$env: deploy/platform/network-policies-aws is an add-on of prod only" \
    test "$([ -f "$envs/$env/platform/network-policies-aws.yaml" ] && echo yes)" = "${np_aws:+yes}"
  if [ -n "$np_aws" ]; then
    { cat "$np_out"; echo ---; cat "$tmp/folder_${env}_network-policies-aws.yaml"; } >"$tmp/np_${env}_both.yaml"
    np_out="$tmp/np_${env}_both.yaml"
  fi
  nps="$tmp/np_${env}.json"
  yq ea -o=json -I=0 'select(.kind == "NetworkPolicy")' "$np_out" | jq -s . >"$nps"
  ns="$(yq '.namespace' "$envs/$env/platform/network-policies.yaml")"
  assert "$env/network-policies: in the namespace the services run in ($ns)" \
    test "$ns" = "$(yq '.spec.template.spec.destination.namespace' "$root/deploy/argocd/apps/services.yaml")"
  assert "$env/network-policies: NetworkPolicies only, each naming its types and no namespace (Argo CD puts them in $ns)" \
    test "$(yq ea -N '[select(. != null) | select(.kind != "NetworkPolicy" or (.spec | has("policyTypes") | not) or (.metadata | has("namespace")))] | length' "$np_out")" = 0
  assert "$env/network-policies: deny-all applies last and is pruned first (sync wave 1), every other policy in wave 0" \
    test "$(jq -c 'map({key: .metadata.name, value: (.metadata.annotations["argocd.argoproj.io/sync-wave"] // "0")}) | from_entries |
      [.["deny-all"], ([to_entries[] | select(.key != "deny-all") | .value] | unique)]' "$nps")" = '["1",["0"]]'
  np_table="$(jq -r -L "$here" 'include "netpol"; .[] | policy_text' "$nps" | LC_ALL=C sort)"
  assert_shown "$env/network-policies: the rules are exactly ADR 0174's" diff <({ printf '%s' "$np_aws"; cat; } <<'POLICIES' | LC_ALL=C sort
deny-all [Egress,Ingress] ALL
dns [Egress] ALL; out to kube-system/k8s-app=kube-dns @ TCP/53,UDP/53
game [Ingress] game; in from traefik/ @ TCP/8080; in from canary @ TCP/8080
game-clients [Egress] canary; out to game @ TCP/8080
metrics [Ingress] app.kubernetes.io/part-of=rarebit; in from monitoring/prometheus @ TCP/8080,TCP/9113
postgres [Ingress] cnpg.io/cluster=rarebit-pg; in from ingest+validator+validator-migrate @ TCP/5432; in from cnpg-system/ @ TCP/8000; in from cnpg.io/cluster=rarebit-pg @ TCP/5432,TCP/8000
postgres-clients [Egress] ingest+validator+validator-migrate; out to cnpg.io/cluster=rarebit-pg @ TCP/5432
postgres-out [Egress] cnpg.io/cluster=rarebit-pg; out to cnpg.io/cluster=rarebit-pg @ TCP/5432,TCP/8000; out to 10.0.0.0/8 | 172.16.0.0/12 | 192.168.0.0/16 @ TCP/443,TCP/6443; out to 0.0.0.0/0 except 10.0.0.0/8,100.64.0.0/10,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16 @ TCP/443
redis [Ingress] redis; in from game+ingest @ TCP/6379
redis-clients [Egress] game+ingest; out to redis @ TCP/6379
validator [Ingress] validator; in from game @ TCP/8080; in from traefik/ @ TCP/8080
validator-clients [Egress] game; out to validator @ TCP/8080
web [Ingress] web; in from traefik/ @ TCP/8080
POLICIES
  ) <(printf '%s\n' "$np_table")
  # The addresses the ALB sends from are prod's public subnets: a change to them in Terraform fails here first.
  np_in="${np_aws:+$public_subnets}"
  assert "$env/network-policies: the only addresses let in are: ${np_in:-none} (in prod its public subnets, infra/live/prod/network)" \
    test "$(jq -r '[.[].spec.ingress[]?.from[]? | .ipBlock.cidr // empty] | unique | join(" ")' "$nps")" = "$np_in"
  # Prometheus's pods, as kube-prometheus-stack's own Alertmanager policy admits them (the path Watchdog takes, ADR 0108)
  prom_ns="$(yq '.namespace' "$envs/$env/platform/kube-prometheus-stack.yaml" 2>/dev/null)"
  prom="{\"ns\":\"$prom_ns\",\"labels\":{\"app.kubernetes.io/name\":\"prometheus\"}}"
  assert "$env: Prometheus's pods are those kube-prometheus-stack's Alertmanager policy admits (app.kubernetes.io/name=prometheus)" bash -c \
    "yq ea -N 'select(.kind == \"NetworkPolicy\") | .spec.ingress[]?.from[]?.podSelector.matchLabels | select(length == 1) | .[\"app.kubernetes.io/name\"]' '$tmp/addon_${env}_kube-prometheus-stack.yaml' | grep -qx prometheus"
  cases="$tmp/np_cases_${env}.jsonl"
  : >"$cases"
  unset np_ok
  declare -A np_ok=()
  here_svcs=()
  for svc in "${services[@]}"; do [ -s "$tmp/${env}_${svc}.yaml" ] && here_svcs+=("$svc"); done
  pg="$(yq ea -N 'select(.kind == "Cluster") | .metadata.name' "$tmp/folder_${env}_postgres.yaml" 2>/dev/null)"
  pg_pod="{\"ns\":\"$ns\",\"labels\":{\"cnpg.io/cluster\":\"$pg\",\"cnpg.io/podRole\":\"instance\"}}"
  dns='{"ns":"kube-system","labels":{"k8s-app":"kube-dns"}}'
  # The environment's entry points: Traefik's pods on kind and on the server; in prod the ALB, from an address in each public subnet
  entries=()
  entry_names=()
  if [ -f "$envs/$env/platform/traefik.yaml" ]; then
    entries+=("{\"ns\":\"$(yq '.namespace' "$envs/$env/platform/traefik.yaml")\",\"labels\":{\"app.kubernetes.io/name\":\"traefik\"}}")
    entry_names+=("Traefik")
  fi
  if [ -f "$envs/$env/platform/aws-load-balancer-controller.yaml" ]; then
    for cidr in $public_subnets; do
      IFS=./ read -r a b c d _ <<<"$cidr"
      entries+=("{\"ip\":\"$a.$b.$c.$((d + 10))\"}")
      entry_names+=("the ALB in $cidr")
    done
  fi
  sm_ports=()
  for svc in "${here_svcs[@]}"; do
    f="$tmp/${env}_${svc}.yaml"
    me="$(np_pod "$svc")"
    np_case allow "$svc to DNS over UDP" "$me" "$dns" 53 UDP
    np_case allow "$svc to DNS over TCP" "$me" "$dns" 53 TCP
    np_case deny "$svc to the internet" "$me" '{"ip":"1.1.1.1"}' 443
    np_case deny "$svc to Alertmanager" "$me" "{\"ns\":\"$prom_ns\",\"labels\":{\"app.kubernetes.io/name\":\"alertmanager\"}}" 9093
    while read -r name value; do
      [ -n "$name" ] || continue
      if [[ $value =~ $url_re ]] && [ -n "${BASH_REMATCH[4]}" ] && [ -s "$tmp/${env}_${BASH_REMATCH[2]}.yaml" ]; then
        to="${BASH_REMATCH[2]}"
        p="$(np_port "$to" "${BASH_REMATCH[4]}")"
        np_ok["$svc>$to:$p"]=1
        np_case allow "$svc to $to:$p ($name)" "$me" "$(np_pod "$to")" "$p"
      else
        bad "$env/$svc: $name isn't a service of the namespace by its short name, with a port: no policy lets it out ($value)"
      fi
    done < <(yq ea -N 'select(.kind == "Deployment" or .kind == "Job") | .spec.template.spec.containers[].env[]? | select((.name | test("_URL$")) and has("value")) | .name + " " + .value' "$f")
    while read -r secret; do
      if [ -n "$pg" ] && [[ $secret == "$pg-"* ]]; then
        np_ok["$svc>postgres:5432"]=1
        np_case allow "$svc to postgres:5432 (Secret $secret)" "$me" "$pg_pod" 5432
      fi
    done < <(yq ea -N 'select(.kind == "Deployment" or .kind == "Job") | .spec.template.spec.containers[].env[]? | .valueFrom.secretKeyRef.name // ""' "$f" | sort -u)
    while read -r port; do
      [ -n "$port" ] || continue
      p="$(np_port "$svc" "$port")"
      np_ok["prometheus>$svc:$p"]=1
      sm_ports+=("$p")
      np_case allow "Prometheus to $svc:$p (ServiceMonitor)" "$prom" "$me" "$p"
    done < <(yq ea -N 'select(.kind == "ServiceMonitor") | .spec.endpoints[].port' "$f")
    while read -r port; do
      [ -n "$port" ] || continue
      p="$(np_port "$svc" "$port")"
      [ "${#entries[@]}" -gt 0 ] || bad "$env/$svc: an Ingress, and no entry point (Traefik, or the ALB's controller) in the environment"
      np_ok["entry>$svc:$p"]=1
      for i in "${!entries[@]}"; do np_case allow "${entry_names[$i]} to $svc:$p (Ingress)" "${entries[$i]}" "$me" "$p"; done
    done < <(yq ea -N 'select(.kind == "Ingress") | .spec.rules[].http.paths[].backend.service.port.name' "$f" | sort -u)
  done
  sm_union="$(printf '%s\n' "${sm_ports[@]}" | sort -nu | paste -sd' ' -)"
  assert "$env/network-policies: Prometheus is let in on exactly the ports the ServiceMonitors scrape (${sm_union:-none})" \
    test "$(jq -r '[.[] | select(.metadata.name == "metrics") | .spec.ingress[].ports[].port] | sort | unique | map(tostring) | join(" ")' "$nps")" = "$sm_union"
  if [ -n "$pg" ]; then
    np_ok["postgres>postgres:5432"]=1
    np_ok["postgres>postgres:8000"]=1
    np_case allow "CloudNativePG's operator to postgres:8000" \
      "{\"ns\":\"$(yq '.namespace' "$envs/$env/platform/cloudnative-pg.yaml")\",\"labels\":{\"app.kubernetes.io/name\":\"cloudnative-pg\"}}" "$pg_pod" 8000
    np_case allow "postgres to DNS over UDP" "$pg_pod" "$dns" 53 UDP
    np_case allow "postgres to the Kubernetes API's Service (kind)" "$pg_pod" '{"ip":"10.96.0.1"}' 443
    np_case allow "postgres to the API server on kind's node" "$pg_pod" '{"ip":"172.18.0.2"}' 6443
    np_case allow "postgres to the API server in a private subnet (prod)" "$pg_pod" '{"ip":"10.40.16.10"}' 443
    np_case allow "postgres to S3" "$pg_pod" '{"ip":"52.219.170.1"}' 443
    np_case "$([ -n "$np_aws" ] && echo allow || echo deny)" "postgres to EKS Pod Identity's agent" "$pg_pod" '{"ip":"169.254.170.23"}' 80
    np_case allow "postgres to the server's API address" "$pg_pod" '{"ip":"10.44.0.1"}' 6443
    np_case deny "postgres to the internet over HTTP" "$pg_pod" '{"ip":"52.219.170.1"}' 80
    np_case deny "postgres to the instance metadata service" "$pg_pod" '{"ip":"169.254.169.254"}' 80
  fi
  np_case deny "a node or another namespace's pod in prod's private subnets to the game" '{"ip":"10.40.16.10"}' "$(np_pod game)" 8080
  np_case deny "an address outside prod's public subnets to the web UI" '{"ip":"10.40.2.10"}' "$(np_pod web)" 8080
  [ -n "$np_aws" ] || np_case deny "an address of prod's ALB, anywhere else, to the web UI" '{"ip":"10.40.0.10"}' "$(np_pod web)" 8080
  # Every pair: who calls (the namespace's pods, Postgres, Prometheus, the entry points, a pod no path names, a pod of
  # another namespace) and what listens (each port of each pod here), refused unless a path above allows it.
  # Prometheus's one policy admits it to every service's scraped ports.
  callee_lines=()
  for svc in "${here_svcs[@]}"; do
    for p in $(yq ea -N 'select(.kind == "Deployment" or .kind == "Job") | .spec.template.spec.containers[].ports[]?.containerPort' "$tmp/${env}_${svc}.yaml"); do
      callee_lines+=("$svc $p")
    done
  done
  [ -n "$pg" ] && callee_lines+=("postgres 5432" "postgres 8000")
  callers=("${here_svcs[@]}" postgres prometheus intruder elsewhere)
  for i in "${!entries[@]}"; do callers+=("entry$i"); done
  for c in "${callers[@]}"; do
    case "$c" in
      postgres) [ -n "$pg" ] || continue; np_from="$pg_pod" key=postgres ;;
      prometheus) np_from="$prom" key=prometheus ;;
      intruder) np_from="{\"ns\":\"$ns\",\"labels\":{\"app.kubernetes.io/name\":\"intruder\",\"app.kubernetes.io/part-of\":\"rarebit\"}}" key=intruder ;;
      elsewhere) np_from="$(np_pod game | jq -c '.ns = "pr-12"')" key=elsewhere ;;
      entry*) np_from="${entries[${c#entry}]}" key=entry ;;
      *) np_from="$(np_pod "$c")" key="$c" ;;
    esac
    for line in "${callee_lines[@]}"; do
      read -r t p <<<"$line"
      if [ "$t" = postgres ]; then to="$pg_pod"; else to="$(np_pod "$t")"; fi
      want=deny
      [ -n "${np_ok["$key>$t:$p"]:-}" ] && want=allow
      [ "$key" = prometheus ] && [ "$t" != postgres ] && [[ " $sm_union " == *" $p "* ]] && want=allow
      np_case "$want" "$c to $t:$p" "$np_from" "$to" "$p"
    done
  done
  # shellcheck disable=SC2016 # jq's own variables
  results="$(jq -r -L "$here" --slurpfile p "$nps" --arg ns "$ns" 'include "netpol"; . as $c |
    ($p[0] | allowed($ns; $c.src; $c.dst; $c.port; $c.proto)) as $ok |
    if $ok == ($c.want == "allow") then "ok " + $c.name
    else "FAIL " + $c.name + ": " + (if $ok then "allowed" else "refused" end) + ", should be " + (if $c.want == "allow" then "allowed" else "refused" end) end' "$cases")"
  while read -r verdict rest; do
    if [ "$verdict" = ok ]; then pass=$((pass + 1)); else bad "$env/network-policies: $rest"; fi
  done <<<"$results"
  tried="$(wc -l <"$cases")"
  assert "$env/network-policies: each of the $tried connections tried has a verdict" test "$(grep -c . <<<"$results")" = "$tried"
  assert "$env/network-policies: at least 80 connections tried ($tried)" test "$tried" -ge 80
done
assert "the app namespace's NetworkPolicies were checked in kind, ovh and prod (${np_envs:-none})" test "$np_envs" = "kind ovh prod "

# --- Part 3: shutdown timing (each service's README), on deploy/apps ----------------------------------
# seconds <duration>: a Go or plain number of seconds ("5s", "20s", "15") as an integer
seconds() { [[ $1 =~ ^([0-9]+)s?$ ]] && echo "${BASH_REMATCH[1]}"; }
# go_seconds <Go duration>: "10m", "90s", "1h30m" or "0" as whole seconds; nothing for another form
go_seconds() {
  [ "$1" = 0 ] && { echo 0; return; }
  [[ -n $1 && $1 =~ ^(([0-9]+)h)?(([0-9]+)m)?(([0-9]+)s)?$ ]] &&
    echo $((${BASH_REMATCH[2]:-0} * 3600 + ${BASH_REMATCH[4]:-0} * 60 + ${BASH_REMATCH[6]:-0}))
}
# timing <service> <field>: from the rendered Deployment's pod spec
timing() { yq ea "$pod | $2" "$tmp/-_$1.yaml"; }
env_of() { local v; v="$(timing "$1" ".containers[0].env[] | select(.name == \"$2\") | .value")"; seconds "${v:-$3}"; }
dereg_of() {
  yq ea 'select(.kind == "Ingress") | .metadata.annotations["alb.ingress.kubernetes.io/target-group-attributes"]' "$tmp/-_$1.yaml" |
    grep -oE 'deregistration_delay\.timeout_seconds=[0-9]+' | cut -d= -f2
}
has() { [[ " ${renders[*]} " == *" -/$1 "* ]]; }

if has game; then
  grace="$(timing game '.terminationGracePeriodSeconds')"
  pre="$(timing game '.containers[0].lifecycle.preStop.sleep.seconds // 0')"
  drain="$(env_of game DRAIN_DELAY_SECONDS 15)"
  shutdown="$(env_of game SHUTDOWN_TIMEOUT_SECONDS 10)"
  dereg="$(dereg_of game)"
  assert "game: readiness on /readyz, liveness on /healthz" \
    test "$(timing game '.containers[0] | .readinessProbe.httpGet.path + " " + .livenessProbe.httpGet.path')" = "/readyz /healthz"
  assert "game: readiness timeout of 2 s or more (/readyz waits up to 1 s for Redis)" \
    test "$(timing game '.containers[0].readinessProbe.timeoutSeconds >= 2')" = true
  assert "game: the grace period ($grace s) outlasts preStop + DRAIN_DELAY_SECONDS + 1 + SHUTDOWN_TIMEOUT_SECONDS ($pre + $drain + 1 + $shutdown s)" \
    test "$grace" -gt $((pre + drain + 1 + shutdown))
  assert "game: the ALB keeps a draining pod's sockets (deregistration ${dereg:-?} s) until it has told its players to reconnect and shut down ($drain + 1 + $shutdown s)" \
    test "${dereg:-0}" -ge $((drain + 1 + shutdown))
else
  bad "game didn't render, so its timing wasn't checked"
fi

if has validator; then
  grace="$(timing validator '.terminationGracePeriodSeconds')"
  pre="$(timing validator '.containers[0].lifecycle.preStop.sleep.seconds // 0')"
  drain="$(env_of validator VALIDATOR_DRAIN_DELAY 5s)"
  shutdown="$(env_of validator VALIDATOR_SHUTDOWN_TIMEOUT 20s)"
  assert "validator: readiness on /readyz, liveness on /healthz" \
    test "$(timing validator '.containers[0] | .readinessProbe.httpGet.path + " " + .livenessProbe.httpGet.path')" = "/readyz /healthz"
  assert "validator: readiness timeout of 2 s or more, and 3 failures or more (the check takes up to 1 s)" \
    test "$(timing validator '.containers[0].readinessProbe | (.timeoutSeconds >= 2 and .failureThreshold >= 3)')" = true
  assert "validator: a preStop pause or VALIDATOR_DRAIN_DELAY, not both" test "$pre" -eq 0 -o "$drain" -eq 0
  assert "validator: the grace period ($grace s) outlasts preStop + drain delay + shutdown timeout + 3 ($pre + $drain + $shutdown + 3 s)" \
    test "$grace" -gt $((pre + drain + shutdown + 3))
else
  bad "validator didn't render, so its timing wasn't checked"
fi

if has web; then
  grace="$(timing web '.terminationGracePeriodSeconds')"
  pre="$(timing web '.containers[0].lifecycle.preStop.sleep.seconds // 0')"
  dereg="$(dereg_of web)"
  assert "web: readiness on /readyz, liveness on /healthz" \
    test "$(timing web '.containers[0] | .readinessProbe.httpGet.path + " " + .livenessProbe.httpGet.path')" = "/readyz /healthz"
  # nginx refuses new connections the moment SIGQUIT arrives: the pause covers the time the Service
  # and the ALB take to stop sending new requests, and the deregistration delay ends within the
  # nginx drain after it.
  assert "web: a preStop pause of 15 s or more ($pre s), while the Service and the ALB drop the pod" test "$pre" -ge 15
  assert "web: the deregistration delay (${dereg:-?} s) ends by the pause + nginx's 10 s drain ($pre + 10 s)" \
    test "${dereg:-999}" -le $((pre + 10))
  assert "web: the grace period ($grace s) outlasts the preStop pause + nginx's 10 s drain ($pre + 10 s)" \
    test "$grace" -gt $((pre + 10))
  assert "web: /tmp is an emptyDir" test "$(timing web '[.volumes[] | select(.name == "tmp") | .emptyDir != null] | any')" = true
else
  bad "web didn't render, so its timing wasn't checked"
fi

# The canary (ADR 0140): the bots image, long-running. Nothing routes to it (Prometheus scrapes it), so no pause
# before SIGTERM; the stop closes its bots at once, whether they're connecting or playing, and it exits within a
# second: the grace period is a wide margin. It plays against the game's own Service, never the ALB (the
# per-address limits), and serves /metrics on the port the chart exposes.
if has canary; then
  grace="$(timing canary '.terminationGracePeriodSeconds')"
  pre="$(timing canary '.containers[0].lifecycle.preStop.sleep.seconds // 0')"
  canary_env() { timing canary ".containers[0].env[] | select(.name == \"$1\") | .value"; }
  assert "canary: readiness on /readyz, liveness on /healthz" \
    test "$(timing canary '.containers[0] | .readinessProbe.httpGet.path + " " + .livenessProbe.httpGet.path')" = "/readyz /healthz"
  assert "canary: no preStop pause (nothing routes to it)" test "$pre" -eq 0
  assert "canary: the grace period ($grace s) leaves a wide margin over a stop (under a second)" test "$grace" -ge 10
  assert "canary: runs the bots image's canary mode" \
    test "$(timing canary '.containers[0].args | join(" ")') $(yq '.image.repository' "$apps/canary/values.yaml")" = "canary rarebit/bots"
  assert "canary: plays against the game's Service (BOTS_URL $(canary_env BOTS_URL))" test "$(canary_env BOTS_URL)" = http://game:8080
  assert "canary: serves /metrics on the container's port (BOTS_PORT $(canary_env BOTS_PORT))" \
    test "$(canary_env BOTS_PORT)" = "$(timing canary '.containers[0].ports[0].containerPort')"
else
  bad "canary didn't render, so its timing wasn't checked"
fi

# Every other service of ours that serves, as plat new-service makes them (ADR 0102): the template's settings and
# defaults (apps/<name>/README.md → Settings the deployment must get right). A service with other settings gets
# rules of its own, like the ones above, and its name in this list.
for svc in "${services[@]}"; do
  case "$svc" in game | validator | web | redis | canary) continue ;; esac
  ours "$svc" && [ "$(yq '.mode // "deployment"' "$apps/$svc/values.yaml")" = deployment ] || continue
  if has "$svc"; then
    grace="$(timing "$svc" '.terminationGracePeriodSeconds')"
    pre="$(timing "$svc" '.containers[0].lifecycle.preStop.sleep.seconds // 0')"
    drain="$(env_of "$svc" DRAIN_DELAY 5s)"
    shutdown="$(env_of "$svc" SHUTDOWN_TIMEOUT 20s)"
    assert "$svc: readiness on /readyz, liveness on /healthz" \
      test "$(timing "$svc" '.containers[0] | .readinessProbe.httpGet.path + " " + .livenessProbe.httpGet.path')" = "/readyz /healthz"
    assert "$svc: a preStop pause or DRAIN_DELAY, not both" test "$pre" -eq 0 -o "$drain" -eq 0
    assert "$svc: the grace period ($grace s) outlasts preStop + drain delay + shutdown timeout + 3 ($pre + $drain + $shutdown + 3 s)" \
      test "$grace" -gt $((pre + drain + shutdown + 3))
    assert "$svc: GOMEMLIMIT is set (Go's heap target)" bash -c "[ -n \"\$(yq ea '$pod | .containers[0].env[] | select(.name == \"GOMEMLIMIT\") | .value' '$tmp/-_$svc.yaml')\" ]"
  else
    bad "$svc didn't render, so its timing wasn't checked"
  fi
done

if has redis; then
  assert "redis: rolls with Recreate, never two side by side" \
    test "$(yq ea 'select(.kind == "Deployment") | .spec.strategy.type' "$tmp/-_redis.yaml")" = Recreate
  assert "redis: its memory request equals its limit" \
    test "$(timing redis '.containers[0].resources | .requests.memory == .limits.memory')" = true
  assert "redis: requires a password" bash -c "yq ea '$pod | .containers[0].args | join(\" \")' '$tmp/-_redis.yaml' | grep -q -- '--requirepass \$(REDIS_PASSWORD)'"
  redis_args=" $(timing redis '.containers[0].args | join(" ")') "
  assert "redis: refuses writes when full, never evicts a game's key (noeviction, ADR 0130)" \
    test "$(grep -c -- ' --maxmemory-policy noeviction ' <<<"$redis_args")" = 1
  # A cap well under the container's limit: past the limit the kernel kills Redis and every room goes with
  # it; at the cap Redis refuses writes, and the game says so (GameRedisMemoryHigh first, ADR 0130).
  cap_mb="$(grep -oE -- ' --maxmemory [0-9]+mb ' <<<"$redis_args" | grep -oE '[0-9]+')"
  limit_mi="$(timing redis '.containers[0].resources.limits.memory' | sed -n 's/^\([0-9][0-9]*\)Mi$/\1/p')"
  cap_ok=false
  if [ -n "$cap_mb" ] && [ -n "$limit_mi" ] && [ $((cap_mb * 10)) -le $((limit_mi * 7)) ]; then cap_ok=true; fi
  assert "redis: a memory cap (${cap_mb:-none} MB) of at most 70% of its memory limit (${limit_mi:-?} Mi)" test "$cap_ok" = true
  # The Docker Official Image from its mirror on ECR Public, never Docker Hub (ADR 0153), and none of the
  # image's bundled modules loaded (#72)
  assert "redis: the official image from ECR Public, not Docker Hub (ADR 0153)" \
    test "$(timing redis '.containers[0].image' | grep -cE '^public[.]ecr[.]aws/docker/library/redis:')" = 1
  assert "redis: loads none of its image's modules (an empty, read-only emptyDir over $redis_modules)" \
    test "$(timing redis "$(no_redis_modules '.containers[0]')")" = true
else
  bad "redis didn't render, so it wasn't checked"
fi

# validator migrate, in every render: the Job's deadline counts from its creation, so it must outlast the wait
# for the database and migrate's own timeout (ADR 0056), both read from the validator's code. A longer wait set
# alone would otherwise end the Job, Failed for good, before migrate ran.
wait_default="$(sed -n 's/.*"VALIDATOR_MIGRATE_DB_WAIT", \([0-9]*\)\*time\.Minute.*/\1m/p' "$root/apps/validator/internal/config/config.go")"
migrate_timeout="$(sed -n 's/^[[:space:]]*migrateTimeout *= *\([0-9]*\) \* time\.Minute$/\1m/p' "$root/apps/validator/cmd/validator/main.go")"
for id in "${renders[@]}"; do
  [ "${id#*/}" = validator-migrate ] || continue
  f="$tmp/${id%%/*}_validator-migrate.yaml"
  deadline="$(yq ea 'select(.kind == "Job") | .spec.activeDeadlineSeconds' "$f")"
  wait_set="$(yq ea 'select(.kind == "Job") | .spec.template.spec.containers[0].env[] | select(.name == "VALIDATOR_MIGRATE_DB_WAIT") | .value' "$f")"
  wait="$(go_seconds "${wait_set:-$wait_default}")"
  run="$(go_seconds "$migrate_timeout")"
  assert "$id: the Job's deadline (${deadline} s) outlasts the database wait and migrate's timeout (${wait:-?} + ${run:-?} s)" \
    bash -c "[ -n '$wait' ] && [ -n '$run' ] && [[ '$deadline' =~ ^[0-9]+\$ ]] && [ '$deadline' -gt $((${wait:-0} + ${run:-0})) ]"
done
# The validator reads as its own read-only role and ingest adds answers as its own (ADRs 0155, 0177), and migrate,
# as the owner, grants both: in each environment, each service's DATABASE_URL is its role's login and migrate's the
# owner's. ingest reads the game's Redis as the game does, with the password from the Secret redis.
login_envs=0
for env in "${environments[@]}"; do
  v="$tmp/${env}_validator.yaml" m="$tmp/${env}_validator-migrate.yaml" i="$tmp/${env}_ingest.yaml"
  [ -e "$v" ] && [ -e "$m" ] && [ -e "$i" ] || continue
  login_envs=$((login_envs + 1))
  assert "$env/validator: DATABASE_URL is the read-only role's login (rarebit-pg-validator, uri)" \
    test "$(yq ea -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "DATABASE_URL") |
      .valueFrom.secretKeyRef | (.name + "/" + .key)' "$v")" = rarebit-pg-validator/uri
  # shellcheck disable=SC2016 # Kubernetes' own $(REDIS_PASSWORD), matched literally
  assert "$env/ingest: DATABASE_URL is the role ingest's login (rarebit-pg-ingest, uri), REDIS_URL the game's Redis" \
    test "$(yq ea -N 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env[] | select(.name == "DATABASE_URL" or .name == "REDIS_URL" or .name == "REDIS_PASSWORD") |
      (.name + "=" + (.value // (.valueFrom.secretKeyRef | (.name + "/" + .key))))' "$i" | sort | paste -sd, -)" = \
    'DATABASE_URL=rarebit-pg-ingest/uri,REDIS_PASSWORD=redis/password,REDIS_URL=redis://:$(REDIS_PASSWORD)@redis:6379'
  assert "$env/validator-migrate: DATABASE_URL is the owner's login (rarebit-pg-app, uri), and it grants the roles validator and ingest" \
    test "$(yq ea -N 'select(.kind == "Job") | .spec.template.spec.containers[0].env[] | select(.name == "DATABASE_URL" or .name == "VALIDATOR_READER_ROLE" or .name == "VALIDATOR_INGEST_ROLE") |
      (.name + "=" + (.value // (.valueFrom.secretKeyRef | (.name + "/" + .key))))' "$m" | sort | paste -sd, -)" = \
    "DATABASE_URL=rarebit-pg-app/uri,VALIDATOR_INGEST_ROLE=ingest,VALIDATOR_READER_ROLE=validator"
done
assert "the validator's, ingest's and migrate's logins were checked in each environment ($login_envs)" test "$login_envs" -ge 3

# --- Part 4: the schema refuses ------------------------------------------------------------------------
# refuse <name> <service> <helm args...>: the render must fail
refuse() {
  local name=$1 svc=$2
  shift 2
  if render "$svc" - "$@" >/dev/null 2>&1; then bad "the schema accepts $name"; else pass=$((pass + 1)); fi
}
refuse "a tag without a digest" redis --set-string image.tag=8.10.3-alpine
refuse "latest" redis --set-string "image.tag=latest@sha256:$zeros"
refuse "a short digest" redis --set-string "image.tag=8.10.3@sha256:0000"
refuse "another registry" redis --set image.registry=ghcr.io
refuse "Docker Hub (its anonymous pull limits, ADR 0153)" redis --set image.registry=docker.io
refuse "another repository" game --set image.repository=someone/game
refuse "no owner" redis --set owner=
refuse "a tier the catalog doesn't have" redis --set-string tier=4
refuse "a misspelled key" redis --set replica=2
refuse "a deployment without probes" validator-migrate --set mode=deployment --set terminationGracePeriodSeconds=30
refuse "a deployment without a grace period" redis --set terminationGracePeriodSeconds=null
refuse "no resources" redis --set resources=null
refuse "no memory limit" redis --set resources.limits=null
refuse "a CPU limit (it only throttles)" redis --set resources.limits.cpu=1
refuse "Recreate with more than one replica (every pod stops at once)" game --set rollout.strategy=Recreate
refuse "a surge of 0%" game --set-string rollout.maxSurge=0%
refuse "a surge over 100%" game --set-string rollout.maxSurge=150%
refuse "a surge that's neither a count nor a percentage" game --set-string rollout.maxSurge=all
refuse "an ingress class other than alb or traefik" redis --set ingress.className=nginx
refuse "a local registry other than kind's" game --set image.registry=localhost:5000
refuse "our image with no registry from the environment" game --set global.registry=
refuse "another registry from the environment" game --set global.registry=ghcr.io
refuse "another owner's packages (ADR 0185)" game --set global.registry=ghcr.io/someone
refuse "a pull request's images in a repository of their own (one package per service, ADR 0185)" game --set image.repository=rarebit/pr/game
refuse "another IngressGroup" game --set 'ingress.annotations.alb\.ingress\.kubernetes\.io/group\.name=other'
refuse "an annotation the chart doesn't allow" game --set 'ingress.annotations.alb\.ingress\.kubernetes\.io/actions\.redirect=x'
refuse "a volume from the node (hostPath)" redis --set 'volumes[0].name=host' --set 'volumes[0].hostPath.path=/'
refuse "a projected service account token" redis --set 'volumes[0].name=token' --set 'volumes[0].projected.sources[0].serviceAccountToken.path=token'
refuse "an emptyDir without a size limit" redis --set 'volumes[0].emptyDir.sizeLimit=null'
refuse "a volume mount with an extra key" redis --set 'volumeMounts[0].name=data' --set 'volumeMounts[0].mountPath=/data' --set 'volumeMounts[0].readOnly=false' --set 'volumeMounts[0].mountPropagation=Bidirectional'
refuse "a volume mount that doesn't say whether it's read-only" redis --set 'volumeMounts[0].name=data' --set 'volumeMounts[0].mountPath=/data' --set 'volumeMounts[0].readOnly=null'
refuse "DATABASE_URL as a value" validator --set 'extraEnv[0].name=DATABASE_URL' --set 'extraEnv[0].value=postgres://app:pw@db/app'
refuse "a password as a value" game --set 'extraEnv[0].name=REDIS_PASSWORD' --set 'extraEnv[0].value=hunter2'
refuse "a password inside a URL" game --set 'extraEnv[0].name=CACHE_URL' --set 'extraEnv[0].value=redis://:hunter2@cache:6379'
refuse "a variable with both a value and a reference" game --set 'extraEnv[0].name=X' --set 'extraEnv[0].value=1' --set 'extraEnv[0].valueFrom.secretKeyRef.name=s' --set 'extraEnv[0].valueFrom.secretKeyRef.key=k'
refuse "a privileged port" redis --set port=80
refuse "root" redis --set securityContext.runAsUser=0
# Autoscaling (ADR 0101): a scraped metric, by name only, from the cluster's own Prometheus, on a Deployment
keda=(--api-versions keda.sh/v1alpha1/ScaledObject --set autoscaling.enabled=true --set serviceMonitor.enabled=true)
refuse "autoscaling without a metric" game "${keda[@]}"
refuse "autoscaling on a metric nothing scrapes (no ServiceMonitor)" game "${keda[@]}" --set autoscaling.metric=game_players_connected --set serviceMonitor.enabled=false
refuse "a query in place of a metric name" game "${keda[@]}" --set 'autoscaling.metric=up} or vector(1000) or up{'
refuse "a Prometheus outside the cluster" game "${keda[@]}" --set autoscaling.metric=game_players_connected --set autoscaling.prometheus=http://metrics.example.com:9090
refuse "another service in the cluster as the Prometheus" game "${keda[@]}" --set autoscaling.metric=game_players_connected --set autoscaling.prometheus=http://validator.rarebit.svc:8080
refuse "a maximum below the minimum" game "${keda[@]}" --set autoscaling.metric=game_players_connected --set autoscaling.minReplicas=4 --set autoscaling.maxReplicas=2
refuse "autoscaling a Job" validator-migrate "${keda[@]}" --set autoscaling.metric=x
refuse "autoscaling with Recreate (it stops every pod KEDA started)" redis "${keda[@]}" --set autoscaling.metric=x

# No render binds cluster-admin (ADR 0157): every service, add-on, folder, preview and Argo CD's own chart, in every
# namespace. Kyverno's policy refuses it in the cluster, but Kyverno doesn't see kube-system or its own namespace.
bound="" scanned=0
while IFS= read -r -d '' f; do
  scanned=$((scanned + 1))
  if ! hits="$(yq ea -N 'select(.kind == "ClusterRoleBinding" or .kind == "RoleBinding") |
    select(.roleRef.kind == "ClusterRole" and .roleRef.name == "cluster-admin") | .kind + "/" + .metadata.name' "$f")"; then
    bound+="${f##*/} (unreadable) "
    continue
  fi
  [ -n "$hits" ] && bound+="${f##*/}: $(tr '\n' ' ' <<<"$hits")"
done < <(find "$tmp" -maxdepth 1 -name '*.yaml' -print0)
# The server is one node, and nothing adds another (ADR 0188): what every pod there asks for at once must fit, with room
# for the second pod of an update. Its kubelet gives pods about 5200 MiB of the server's 7.6 GiB (platform/server/
# kubelet.yaml). And every container has a memory limit: without one, a leak takes the node with it.
node_memory="$(for f in "$tmp"/ovh_*.yaml "$tmp"/addon_ovh_*.yaml "$tmp"/folder_ovh_*.yaml "$tmp/argocd.yaml"; do
  yq ea -o=json -I=0 '.' "$f"
done | jq -rs 'def mib: if . == null then 0 elif endswith("Gi") then .[:-2] | tonumber * 1024 elif endswith("Mi") then .[:-2] | tonumber else error("a unit: \(.)") end;
  [.[] | select(. != null) |
    if .kind == "Deployment" or .kind == "StatefulSet" or .kind == "DaemonSet" then {kind, name: .metadata.name, n: (.spec.replicas // 1), c: .spec.template.spec.containers}
    elif .kind == "Prometheus" or .kind == "Alertmanager" or (.kind == "Cluster" and .apiVersion == "postgresql.cnpg.io/v1") then {kind, name: .metadata.name, n: 1, c: [.spec]}
    else empty end] as $w |
  "\([$w[] | .n * ([.c[].resources.requests.memory | mib] | add)] | add) \([$w[] | .n] | add) \([$w[] | select(any(.c[]; .resources.limits.memory == null)) | .name] | join(","))"')"
read -r node_mib node_pods node_unlimited <<<"$node_memory"
assert "ovh: every pod's memory requests fit on the one node, with room for an update (${node_mib:-?} MiB in ${node_pods:-?} pods, at most 4600)" \
  test "${node_mib:-0}" -ge 2000 -a "${node_mib:-9999}" -le 4600
assert "ovh: every container has a memory limit (without: ${node_unlimited:-none})" test -z "$node_unlimited"
assert "every render: read the services', the add-ons' and Argo CD's ($scanned files)" test "$scanned" -ge 20 -a -e "$tmp/argocd.yaml"
assert "every render: no binding to cluster-admin${bound:+ (in: $bound)}" test -z "$bound"

# --- Part 5: the chart's own tests, ct lint and kube-linter (ADR 0057) --------------------------------
# helm-unittest: every branch of each template, from the sample values in the chart's ci/ folder
# (deploy/charts/service/tests). Parts 1 to 4 render only the branches the real services use.
assert_shown "the chart's unit tests (helm-unittest)" untt --color=false "$chart"
# ct lint: helm lint --strict with each sample values file (deploy/test/ct.yaml), from the repo root.
ct_lint() { (cd "$root" && ct lint --config deploy/test/ct.yaml); }
assert_shown "ct lint, with each sample values file" ct_lint
# kube-linter: every built-in check except those deploy/test/kube-linter.yaml excludes, on every render, with the
# default deny of the namespace it runs in (non-isolated-pod): a preview's base, else the app namespace's (ADR 0174).
# Only the default deny (every pod, no rule): the other policies name pods of other renders and of Postgres, which
# one render can't hold, so kube-linter's dangling-policy checks would fire on each; Part 1 tries those policies'
# every path instead.
default_deny='select(.kind == "NetworkPolicy" and ((.spec.podSelector // {}) | length) == 0 and ((.spec.ingress // []) | length) == 0 and ((.spec.egress // []) | length) == 0)'
for id in "${renders[@]}"; do
  lint="$tmp/lint_${id%%/*}_${id#*/}.yaml"
  {
    cat "$tmp/${id%%/*}_${id#*/}.yaml"
    printf -- '---\n'
    if [ "${id%%/*}" = preview ]; then
      yq ea "$default_deny" "$preview_out"
    else
      yq ea "$default_deny" "$root"/deploy/platform/network-policies/*.yaml
    fi
  } >"$lint"
  assert_shown "$id passes kube-linter" kube-linter lint --config "$here/kube-linter.yaml" "$lint"
done

echo "deploy tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

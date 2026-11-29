#!/usr/bin/env bash
# The local Kubernetes environment: a kind cluster in which Argo CD deploys everything from git (ADRs 0051,
# 0052, docs/runbooks/kind.md).
#
#   bash deploy/kind/kind.sh up     (make kind-up)    the cluster, a local registry with images built from
#                                                     your checkout, Argo CD, then everything else from git
#   bash deploy/kind/kind.sh down   (make kind-down)  deletes the cluster and the registry
#
# Run it in WSL from the repo root (mise's tools). It changes only Docker on this machine, never AWS. Argo CD
# reads git from GitHub, so it deploys the branch as pushed: push before up (KIND_REVISION picks another).
# up can run again: it rebuilds the images, and Argo CD rolls out the ones that changed.
set -euo pipefail
shopt -s inherit_errexit

cluster=rarebit
ctx=kind-rarebit
port=8090 # deploy/kind/cluster.yaml publishes Traefik there
registry=kind-registry
registry_port=5001
# registry 3.1.2, uploaded 2026-11-11, by digest
registry_image=docker.io/library/registry:3.1.2@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c
# Chart argo-cd 10.19.1 (2026-11-24), the first with Argo CD v3.6.3: under 7 days old, taken for the
# security fixes it carries (deploy/argocd/values.yaml, ADR 0051)
argocd_chart=10.19.1

die() {
  printf 'kind: %s\n' "$*" >&2
  exit 2
}
usage() { die "usage: bash deploy/kind/kind.sh up|down"; }
step() { printf '\n== %s  [%dm%02ds]\n' "$*" $((SECONDS / 60)) $((SECONDS % 60)); }
kc() { kubectl --context "$ctx" "$@"; }
hm() { helm --kube-context "$ctx" "$@"; }

preflight() {
  local tool
  for tool in docker kind kubectl helm git yq curl openssl make; do
    command -v "$tool" >/dev/null || die "$tool isn't on PATH: run this in WSL from the repo root, after mise install"
  done
  docker info >/dev/null 2>&1 || die "Docker doesn't answer: start Docker Desktop"
}

# What Argo CD deploys: the branch on GitHub, by name, so a push is the next deploy.
revision_to_deploy() {
  local revision="${KIND_REVISION:-$(git branch --show-current)}" remote
  [ -n "$revision" ] || die "no branch checked out: set KIND_REVISION to the branch Argo CD should deploy"
  [[ $revision =~ ^[A-Za-z0-9._/-]+$ ]] || die "KIND_REVISION isn't a branch name: $revision"
  remote="$(git ls-remote origin "refs/heads/$revision" | cut -f1)" || die "couldn't read origin"
  [ -n "$remote" ] || die "origin has no branch $revision: push it first, since Argo CD reads git from GitHub"
  if [ -z "${KIND_REVISION:-}" ] && [ "$remote" != "$(git rev-parse HEAD)" ]; then
    printf 'kind: note: origin/%s is at %s and your checkout at %s. Argo CD deploys what origin has, with images built from your checkout.\n' \
      "$revision" "${remote:0:7}" "$(git rev-parse --short=7 HEAD)" >&2
  fi
  echo "$revision"
}

# The registry the nodes pull from: localhost:5001 on this machine, and the same name inside each node,
# where containerd sends it to the registry container on kind's network (kind's documented setup).
start_registry() {
  if [ "$(docker inspect -f '{{.State.Running}}' "$registry" 2>/dev/null || true)" != true ]; then
    docker rm -fv "$registry" >/dev/null 2>&1 || true
    docker run -d --restart=unless-stopped -p "127.0.0.1:$registry_port:5000" --network bridge \
      --name "$registry" "$registry_image" >/dev/null
  fi
}

connect_registry() {
  local node dir="/etc/containerd/certs.d/localhost:$registry_port"
  for node in $(kind get nodes --name "$cluster"); do
    docker exec "$node" mkdir -p "$dir"
    printf '[host."http://%s:5000"]\n' "$registry" | docker exec -i "$node" cp /dev/stdin "$dir/hosts.toml"
  done
  if [ "$(docker inspect -f '{{json .NetworkSettings.Networks.kind}}' "$registry")" = null ]; then
    docker network connect kind "$registry"
  fi
}

# The checkout's short commit, with -dirty when the working tree has changes
source_tag() {
  local sha status
  sha="$(git rev-parse --short=7 HEAD)"
  status="$(git status --porcelain)"
  echo "$sha${status:+-dirty}"
}

# build_and_push <service> <tag>: the image from this checkout, pushed; prints <tag>@<digest>
build_and_push() {
  local svc=$1 tag=$2 ref digest var
  ref="localhost:$registry_port/rarebit/$svc:$tag"
  var="$(tr '[:lower:]' '[:upper:]' <<<"$svc")_IMAGE"
  make --no-print-directory "$svc-image" "$var=$ref" >&2
  docker push -q "$ref" >/dev/null
  digest="$(docker image inspect "$ref" --format '{{range .RepoDigests}}{{println .}}{{end}}' |
    grep -m1 "^localhost:$registry_port/rarebit/$svc@" | cut -d@ -f2)"
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || die "no digest for $ref after the push"
  echo "$tag@$digest"
}

# wait_synced <application...>: until each is Synced and Healthy, for up to 20 minutes: a cold start pulls every add-on's images, and some syncs wait on a CRD
wait_synced() {
  local end=$((SECONDS + 1200)) app state waiting
  while :; do
    waiting=()
    for app in "$@"; do
      state="$(kc -n argocd get application "$app" -o jsonpath='{.status.sync.status}/{.status.health.status}' 2>/dev/null || true)"
      [ "$state" = Synced/Healthy ] || waiting+=("$app=${state:-not created yet}")
    done
    [ "${#waiting[@]}" -eq 0 ] && return 0
    [ "$SECONDS" -lt "$end" ] || die "not Synced and Healthy after 20 min: ${waiting[*]} (docs/runbooks/kind.md)"
    printf '  waiting: %s\n' "${waiting[*]}"
    sleep 15
  done
}

up() {
  local revision svc tags=() apps=() f
  revision="$(revision_to_deploy)"

  step "Registry"
  start_registry
  step "Cluster"
  # grep without -q reads all of kind's output, so pipefail never sees kind cut off by an early exit
  kind get clusters 2>/dev/null | grep -x "$cluster" >/dev/null ||
    kind create cluster --config deploy/kind/cluster.yaml --wait 3m
  connect_registry

  # Images before Argo CD: its first sync needs every tag. Each tag names the commit it's built from, read
  # just before its build, as the image's own label is (the Makefile's IMAGE_SHA).
  for svc in validator game web; do
    step "Image: $svc"
    tags+=("$svc=$(build_and_push "$svc" "local-$(source_tag)")")
  done

  step "Argo CD"
  hm upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm --version "$argocd_chart" \
    -n argocd --create-namespace -f deploy/argocd/values.yaml --wait --timeout 10m

  # Before the first sync, once: the namespaces that hold secrets git can't hold, and those secrets, kept on
  # every run after. Argo CD owns the app namespace after (its namespace Application); monitoring gets the
  # same Pod Security labels Argo CD gives the namespaces it creates (deploy/argocd/apps/platform.yaml).
  step "Namespaces, Redis's and Grafana's passwords"
  kc get namespace rarebit >/dev/null 2>&1 || kc apply -f deploy/platform/namespace/namespace.yaml
  kc get namespace monitoring >/dev/null 2>&1 || kc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: monitoring
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/enforce-version: v1.37
    pod-security.kubernetes.io/warn: restricted
    pod-security.kubernetes.io/warn-version: v1.37
EOF
  # Through stdin, not the command line, where other processes could read them; without openssl's newline.
  kc -n rarebit get secret redis >/dev/null 2>&1 ||
    openssl rand -hex 24 | tr -d '\n' | kc -n rarebit create secret generic redis --from-file=password=/dev/stdin
  kc -n monitoring get secret grafana-admin >/dev/null 2>&1 ||
    openssl rand -hex 24 | tr -d '\n' | kc -n monitoring create secret generic grafana-admin \
      --from-literal=admin-user=admin --from-file=admin-password=/dev/stdin

  # This cluster as Argo CD sees it: the environment, the branch, and the images built above, which git
  # can't hold. The ApplicationSets read them from here (deploy/argocd/apps).
  step "This cluster's settings for Argo CD"
  local annotations="    rarebit/revision: \"$revision\"
    rarebit/registry: \"localhost:$registry_port\""
  for f in "${tags[@]}"; do
    annotations+="
    rarebit/image-${f%%=*}: \"${f#*=}\""
    # The migrate Job runs the validator's own image.
    [ "${f%%=*}" != validator ] || annotations+="
    rarebit/image-validator-migrate: \"${f#*=}\""
  done
  kc apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: in-cluster
  namespace: argocd
  labels:
    argocd.argoproj.io/secret-type: cluster
    rarebit/env: kind
  annotations:
$annotations
type: Opaque
stringData:
  name: in-cluster
  server: https://kubernetes.default.svc
EOF

  step "The root application ($revision)"
  REVISION="$revision" yq '(select(.kind == "Application") | .spec.source.targetRevision) = strenv(REVISION)' \
    deploy/argocd/root.yaml | kc apply -f -

  step "Argo CD syncs everything from git (5 to 10 min)"
  for f in deploy/envs/kind/platform/*.yaml; do apps+=("$(yq '.addon' "$f")"); done
  for f in deploy/apps/*/; do apps+=("$(basename "$f")"); done
  wait_synced root "${apps[@]}"

  step "Check"
  curl -fsS --retry 10 --retry-delay 3 --retry-all-errors --max-time 5 "http://127.0.0.1:$port/" | grep -q 'id="root"' ||
    die "the page at http://127.0.0.1:$port doesn't answer (docs/runbooks/kind.md)"
  printf '\nRarebit on kind: http://127.0.0.1:%s\n' "$port"
  printf 'Argo CD: kubectl --context %s -n argocd port-forward svc/argocd-server 8091:80, then http://127.0.0.1:8091 as admin\n' "$ctx"
  printf '         (password: kubectl --context %s -n argocd get secret argocd-initial-admin-secret -o jsonpath={.data.password} | base64 -d)\n' "$ctx"
  printf 'Grafana: kubectl --context %s -n monitoring port-forward svc/kube-prometheus-stack-grafana 8092:80, then http://127.0.0.1:8092 as admin\n' "$ctx"
  printf '         (password: kubectl --context %s -n monitoring get secret grafana-admin -o jsonpath={.data.admin-password} | base64 -d)\n' "$ctx"
}

down() {
  step "Cluster"
  kind delete cluster --name "$cluster"
  step "Registry, and the images built for it"
  docker rm -fv "$registry" >/dev/null 2>&1 || true
  local image
  docker image ls --format '{{.Repository}}:{{.Tag}}' | grep "^localhost:$registry_port/rarebit/" |
    while IFS= read -r image; do docker image rm "$image" >/dev/null; done || true
  printf '\nkind is down: no cluster, no registry, no local images.\n'
}

[ $# -eq 1 ] || usage
case "$1" in
  up | down) ;;
  *) usage ;;
esac
cd "$(dirname "$0")/../.."
preflight
"$1"
